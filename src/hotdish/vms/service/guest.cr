require "../service"
require "../netplan"
require "../guest_os"

module Hotdish
  module VMs
    module Service
      OUTPUT_LIMIT    = 4096
      TAILSCALE_RANGE = IPv4::Cidr.parse("100.64.0.0/10")

      DEMOTE_CLOUD_INIT_NETPLAN = GuestOs::DEMOTE_CLOUD_INIT_NETPLAN

      AUTHORIZE_KEY_SCRIPT = <<-'BASH'
        set -euo pipefail
        user="$1"
        key="$2"
        blob="$3"
        home=$(getent passwd "$user" | cut -d: -f6)
        if [ -z "$home" ]; then echo "no such user: $user" >&2; exit 1; fi
        group=$(id -gn "$user")
        install -d -m 700 -o "$user" -g "$group" "$home/.ssh"
        file="$home/.ssh/authorized_keys"
        touch "$file"
        if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then printf '\n' >> "$file"; fi
        if ! awk -v blob="$blob" 'BEGIN { found = 1 } { line = " " $0 " "; if (index(line, " " blob " ") > 0) found = 0 } END { exit found }' "$file"; then
          printf '%s\n' "$key" >> "$file"
        fi
        chown "$user:$group" "$file"
        chmod 600 "$file"
        BASH

      REVOKE_KEY_SCRIPT = <<-'BASH'
        set -euo pipefail
        user="$1"
        blob="$2"
        home=$(getent passwd "$user" | cut -d: -f6)
        if [ -z "$home" ]; then echo "no such user: $user" >&2; exit 1; fi
        file="$home/.ssh/authorized_keys"
        if [ ! -f "$file" ]; then exit 0; fi
        tmp=$(mktemp)
        awk -v blob="$blob" '{ line = " " $0 " "; if (index(line, " " blob " ") == 0) print }' "$file" > "$tmp"
        cat "$tmp" > "$file"
        rm -f "$tmp"
        BASH

      def self.change_ip(vm : VM, address : String?, actor : Audit::Actor, family : Int32? = nil) : Int64
        details = {"requested" => address.presence || "next free"}
        guarded(vm, actor, "vm.change_ip", details) do |current|
          host = host_for(current)
          main = IpPool.address_for(current.id) || raise Error.new("#{current.name} has no address in the IP pool, so there's nothing to change")
          wanted_family = address.presence.try { |text| IPv6.family(text) } || family || main.family
          old = if wanted_family == main.family
                  main
                elsif lead = IpPool.lead_for(current.id, wanted_family)
                  lead
                elsif wanted_family == 6
                  raise ValidationError.new("#{current.name} has no IPv6 address yet. Add one instead")
                else
                  raise ValidationError.new("#{current.name} has no IPv4 address yet. Add one instead")
                end
          if pending = IpPool.reserved_for(current.id)
            raise Error.new("#{current.name} still has #{pending.address} reserved from an earlier change. Check the jobs page and clear it by hand before trying again")
          end
          if address && IPv6.normalize_any(address) == old.address
            raise ValidationError.new("#{current.name} already uses #{old.address}")
          end
          raise ValidationError.new(host.ipv6_update_message) if old.ipv6? && !host.ipv6?
          GuestOs.require!(current, "change its address")
          ensure_agent!(host, current, "the address can't be changed from here")
          fresh = if old.ipv6?
                    IpPool.reserve_ipv6(host.id, current.id, address, IpPool::VlanMatch.only(old.vlan))
                  else
                    IpPool.reserve(host.id, current.id, address, false, current.mac, IpPool::VlanMatch.only(old.vlan))
                  end
          params = {"from" => old.address, "to" => fresh.address}
          begin
            enqueue_claimed("vm.change_ip", host, current.id, current.name, actor, params) do |reporter|
              run_change_ip(host, current, old, fresh, actor, reporter)
            end
          rescue error
            IpPool.release_address(fresh.id)
            raise error
          end
        end
      end

      def self.add_ip(vm : VM, address : String?, actor : Audit::Actor, family : Int32? = nil) : Int64
        guarded(vm, actor, "vm.add_ip", {"requested" => address.presence || "next free"}) do |current|
          host = host_for(current)
          if pending = IpPool.reserved_for(current.id)
            raise Error.new("#{current.name} still has #{pending.address} reserved from an earlier change. Check the jobs page before adding another")
          end
          ipv6 = (address.presence.try { |text| IPv6.family(text) } || family || 4) == 6
          if IpPool.addresses_for(current.id).size >= Networking::MAX_ADDRESSES
            raise ValidationError.new("#{current.name} already has #{Networking::MAX_ADDRESSES} addresses, which is as many as a VM can have")
          end
          raise ValidationError.new(host.ipv6_update_message) if ipv6 && !host.ipv6?
          GuestOs.require!(current, "add an address")
          ensure_agent!(host, current, "an address can't be added from here")
          fresh = if ipv6
                    IpPool.reserve_ipv6(host.id, current.id, address, IpPool.vlan_match_for(current.id))
                  else
                    IpPool.reserve(host.id, current.id, address, false, current.mac, IpPool.vlan_match_for(current.id))
                  end
          begin
            enqueue_claimed("vm.add_ip", host, current.id, current.name, actor, {"address" => fresh.address}) do |reporter|
              run_add_ip(host, current, fresh, actor, reporter)
            end
          rescue error
            IpPool.release_address(fresh.id)
            raise error
          end
        end
      end

      def self.remove_ip(vm : VM, address : String, actor : Audit::Actor) : Int64
        guarded(vm, actor, "vm.remove_ip", {"address" => address}) do |current|
          host = host_for(current)
          wanted = IPv6.normalize_any(address) || raise ValidationError.new("#{address.strip.inspect} doesn't look like an IP address")
          held = IpPool.addresses_for(current.id)
          target = held.find { |entry| entry.address == wanted } || raise ValidationError.new("#{current.name} doesn't use #{wanted}")
          raise ValidationError.new("#{wanted} is #{current.name}'s main address. Change the main address instead") if target.is_primary
          raise Error.new("#{wanted} is still being set up. Wait for that job to finish") unless target.state == "used"
          GuestOs.require!(current, "remove an address")
          ensure_agent!(host, current, "an address can't be removed from here")
          enqueue_claimed("vm.remove_ip", host, current.id, current.name, actor, {"address" => wanted}) do |reporter|
            run_remove_ip(host, current, target, actor, reporter)
          end
        end
      end

      def self.run_command(vm : VM, command : String, actor : Audit::Actor) : HostTypes::ExecResult
        raise ValidationError.new("type a command to run") if command.strip.empty?
        name = vm.name
        begin
          current = Repo.find!(vm.id)
          name = current.name
          ensure_ready!(current)
          result = host_for(current).exec(current.name, ["/bin/bash", "-lc", command])
        rescue error : Error | Host::Error
          Audit.record("vm.run_command", actor, name, {"command" => command, "error" => error.message.to_s}, Audit::Result::Failed)
          raise error.is_a?(Error) ? error : Error.new("couldn't run the command on #{name}: #{error.message}")
        end
        output = result.stdout + result.stderr
        Audit.record("vm.run_command", actor, name, {
          "command"   => command,
          "exit_code" => result.exit_code.to_s,
          "timed_out" => result.timed_out.to_s,
          "output"    => truncate(output, OUTPUT_LIMIT),
        }, result.success? ? Audit::Result::Ok : Audit::Result::Failed)
        result
      end

      def self.push_ssh_key(vm : VM, key_id : Int64, actor : Audit::Actor) : Nil
        key = SSHKeys.find?(key_id) || raise ValidationError.new("that SSH key doesn't exist")
        guarded(vm, actor, "vm.push_ssh_key", {"key" => key.name, "fingerprint" => key.fingerprint}) do |current|
          result = guest_script(current, AUTHORIZE_KEY_SCRIPT, [guest_user(current), key.public_key, key_blob(key.public_key)])
          raise Error.new("couldn't add the key to #{current.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}") unless result.success?
        end
      end

      def self.revoke_ssh_key(vm : VM, key_id : Int64, actor : Audit::Actor) : Nil
        key = SSHKeys.find?(key_id) || raise ValidationError.new("that SSH key doesn't exist")
        guarded(vm, actor, "vm.revoke_ssh_key", {"key" => key.name, "fingerprint" => key.fingerprint}) do |current|
          result = guest_script(current, REVOKE_KEY_SCRIPT, [guest_user(current), key_blob(key.public_key)])
          raise Error.new("couldn't remove the key from #{current.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}") unless result.success?
        end
      end

      def self.refresh_guest_info(vm : VM) : Nil
        host = Hosts.get?(vm.host_id)
        return unless host
        interfaces = host.guest_interfaces(vm.name)
        return if interfaces.empty?
        address = tailscale_address(interfaces)
        if address != vm.tailscale_ip
          Hotdish.db.writer.exec("UPDATE vms SET tailscale_ip = ?, updated_at = unixepoch() WHERE id = ?", address, vm.id)
          Repo.publish_state(vm.id)
        end
        record_tailscale_device(vm, address)
      rescue error : Host::Error
        Log.debug { "couldn't read #{vm.name}'s network interfaces: #{error.message}" }
      end

      private def self.record_tailscale_device(vm : VM, address : String?) : Nil
        return unless address
        client = Tailscale.client?
        return unless client
        device = client.devices.find { |candidate| candidate.addresses.includes?(address) }
        return unless device
        return if device.id == vm.tailscale_device_id
        Hotdish.db.writer.exec("UPDATE vms SET tailscale_device_id = ?, updated_at = unixepoch() WHERE id = ?", device.id, vm.id)
      rescue error
        Log.warn { "couldn't look up #{vm.name}'s Tailscale device: #{error.message}" }
      end

      def self.tailscale_address(interfaces : Array(HostTypes::GuestInterface)) : String?
        interface = interfaces.find { |candidate| candidate.name == "tailscale0" }
        return nil unless interface
        interface.addresses.map { |entry| IPv4.strip_prefix(entry) }.find { |entry| tailscale_ip?(entry) }
      end

      def self.tailscale_ip?(address : String) : Bool
        value = IPv4.parse?(address)
        !value.nil? && TAILSCALE_RANGE.contains?(value)
      end

      private def self.guest_user(vm : VM) : String
        vm.username.presence || Images.find?(vm.image_id).try { |image| Images.username_for(image) } || Settings.string("vm.username")
      end

      private def self.key_blob(public_key : String) : String
        public_key.split(' ')[1]? || public_key
      end

      private def self.guest_script(vm : VM, script : String, args : Array(String)) : HostTypes::ExecResult
        host_for(vm).exec(vm.name, ["/bin/bash", "-c", script, "hotdish"] + args, timeout: 30.seconds)
      end

      private def self.truncate(text : String, limit : Int32) : String
        return text if text.bytesize <= limit
        text.byte_slice(0, limit).scrub
      end

      private def self.run_change_ip(host : Host, vm : VM, old : IpPool::Address, fresh : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"from" => old.address, "to" => fresh.address}
        begin
          reporter.phase("writing the network config")
          extras = IpPool.addresses_for(vm.id).reject { |entry| entry.id == old.id || entry.id == fresh.id }
          route_ipv6(host, vm, fresh, reporter)
          write_network(host, vm, [fresh] + extras)
          reporter.phase("applying the network config")
          apply_network(host, vm, reporter)
          reporter.phase("waiting for #{fresh.address}")
          unless wait_for_address(host, vm.name, fresh.address)
            raise Error.new("#{vm.name} didn't show #{fresh.address} within #{address_timeout.total_seconds.to_i} seconds")
          end
          reporter.phase("updating the traffic filter")
          host.set_ip_filter(vm.name, vm.mac, ([fresh] + extras).map(&.address))
          IpPool.complete_change(old.id, fresh.id, vm.id)
          reporter.log("#{vm.name} now uses #{fresh.address}, and #{old.address} is released")
          Repo.publish_state(vm.id)
          Audit.record("vm.changed_ip", actor, vm.name, details)
          Vlans.cleanup_unused(host.id, actor)
        rescue error
          IpPool.release_address(fresh.id)
          restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
          Audit.record("vm.changed_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
      end

      private def self.run_add_ip(host : Host, vm : VM, fresh : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"address" => fresh.address}
        begin
          held = IpPool.addresses_for(vm.id)
          route_ipv6(host, vm, fresh, reporter)
          reporter.phase("writing the network config")
          write_network(host, vm, held)
          reporter.phase("applying the network config")
          apply_network(host, vm, reporter)
          reporter.phase("waiting for #{fresh.address}")
          unless wait_for_address(host, vm.name, fresh.address)
            raise Error.new("#{vm.name} didn't show #{fresh.address} within #{address_timeout.total_seconds.to_i} seconds")
          end
          reporter.phase("updating the traffic filter")
          host.set_ip_filter(vm.name, vm.mac, held.map(&.address))
          IpPool.mark_used(fresh.id)
          reporter.log("#{vm.name} now also uses #{fresh.address}")
          Repo.publish_state(vm.id)
          Audit.record("vm.added_ip", actor, vm.name, details)
        rescue error
          IpPool.release_address(fresh.id)
          restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
          Audit.record("vm.added_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
      end

      private def self.run_remove_ip(host : Host, vm : VM, target : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"address" => target.address}
        begin
          remaining = IpPool.addresses_for(vm.id).reject { |entry| entry.id == target.id }
          reporter.phase("writing the network config")
          write_network(host, vm, remaining)
          reporter.phase("applying the network config")
          apply_network(host, vm, reporter)
          reporter.phase("updating the traffic filter")
          host.set_ip_filter(vm.name, vm.mac, remaining.map(&.address))
          IpPool.release_address(target.id)
          reporter.log("#{vm.name} no longer uses #{target.address}")
          Repo.publish_state(vm.id)
          Audit.record("vm.removed_ip", actor, vm.name, details)
          Vlans.cleanup_unused(host.id, actor)
        rescue error
          restore_network(host, vm, IpPool.addresses_for(vm.id), reporter)
          Audit.record("vm.removed_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
      end

      def self.finish_extras(host : Host, vm : VM, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter, cloud_init : Bool) : Nil
        return if network.extra.empty?
        current_agent = begin
          host.supports?(Networking::EXTRAS_FEATURE)
        rescue Host::Error
          false
        end
        profile = GuestOs.profile_for(vm)
        unless current_agent
          reporter.phase("letting the extra addresses through the traffic filter")
          host.set_ip_filter(vm.name, network.mac, network.addresses)
        end
        needs_guest = !current_agent || (cloud_init && profile.try(&.network_manager?) && Networking.policy_routing?(network))
        return unless needs_guest
        words = network.extra.map { |entry| "#{entry.address}/#{entry.prefix}" }.join(", ")
        unless profile
          reporter.log("Hot Dish doesn't know how #{vm.name} sets up its network, so it couldn't write the extra addresses into it. Set #{words} from its Console")
          return
        end
        reporter.phase("writing the extra addresses into #{vm.name}")
        begin
          GuestOs.write_main(host, vm, profile, IpPool.addresses_for(vm.id))
        rescue error : Error | Host::Error
          reporter.log("couldn't write the extra addresses into #{vm.name}: #{error.message}. Set #{words} from its Console")
          return
        end
        begin
          result = GuestOs.apply_main(host, vm, profile, netplan_timeout)
          if result.timed_out || result.success?
            reporter.log("wrote #{words} into #{vm.name}'s network settings")
          else
            reporter.log("#{vm.name} didn't take its new network settings (#{result.stderr.strip.presence || "exit #{result.exit_code}"}). Set #{words} from its Console")
          end
        rescue error : Host::Error
          reporter.log("the VM dropped the connection while applying its network settings, which is expected: #{error.message}")
        end
      end

      private def self.apply_network(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        profile = GuestOs.require!(vm, "apply a network change")
        result = GuestOs.apply_main(host, vm, profile, netplan_timeout)
        return if result.timed_out || result.success?
        tool = profile.network_manager? ? "NetworkManager" : "netplan apply"
        raise Error.new("#{tool} failed on #{vm.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
      rescue error : Host::Error
        reporter.log("the VM dropped the connection while applying the network change, which is expected: #{error.message}")
      end

      private def self.wait_for_address(host : Host, name : String, address : String) : Bool
        deadline = Time.instant + address_timeout
        loop do
          interfaces = begin
            host.guest_interfaces(name)
          rescue Host::Error
            [] of HostTypes::GuestInterface
          end
          wanted = IPv6.normalize_any(address) || address
          return true if interfaces.any? { |interface| interface.addresses.any? { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) == wanted } }
          return false if Time.instant >= deadline
          sleep poll_interval
        end
      end

      private def self.write_network(host : Host, vm : VM, addresses : Array(IpPool::Address)) : Nil
        GuestOs.write_main(host, vm, GuestOs.require!(vm, "write its network settings"), addresses)
      end

      private def self.restore_network(host : Host, vm : VM, addresses : Array(IpPool::Address), reporter : Jobs::Reporter) : Nil
        return if addresses.empty?
        profile = GuestOs.require!(vm, "put its network settings back")
        host.write_file(vm.name, GuestOs.config_path(profile), GuestOs.render_main(profile, vm.mac, addresses, VmDns.for(vm.id)), 0o600)
        GuestOs.apply_main(host, vm, profile, netplan_timeout)
        host.set_ip_filter(vm.name, vm.mac, addresses.map(&.address))
        reporter.log("restored the previous network config on #{vm.name}")
      rescue error
        reporter.log("couldn't restore the previous network config: #{error.message}")
      end

      private def self.route_ipv6(host : Host, vm : VM, fresh : IpPool::Address, reporter : Jobs::Reporter) : Nil
        return unless fresh.ipv6? && fresh.routed
        reporter.phase("routing #{fresh.address} to #{vm.name} on #{host.name}")
        host.prepare_ipv6(vm_bridge(host, vm), [fresh.address])
      end

      def self.vm_bridge(host : Host, vm : VM) : String
        vlan = IpPool.address_for(vm.id).try(&.vlan)
        vlan ? "hdbr#{vlan}" : bridge_for(host)
      end

      private def self.ensure_agent!(host : Host, vm : VM, consequence : String) : Nil
        alive = begin
          host.agent_ping(vm.name)
        rescue Host::Error
          false
        end
        return if alive
        raise AgentDeadError.new("the guest agent on #{vm.name} isn't answering, so #{consequence}. Open the VNC console for #{vm.name}, change the network config by hand, then try again")
      end
    end
  end
end
