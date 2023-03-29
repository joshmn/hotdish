require "../service"
require "../netplan"

module Hotdish
  module VMs
    module Service
      OUTPUT_LIMIT    = 4096
      TAILSCALE_RANGE = IPv4::Cidr.parse("100.64.0.0/10")

      DEMOTE_CLOUD_INIT_NETPLAN = <<-'BASH'
        if [ -f /etc/netplan/50-cloud-init.yaml ]; then mv -f /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.hotdish-old; fi
        BASH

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

      def self.change_ip(vm : VM, address : String?, actor : Audit::Actor) : Int64
        details = {"requested" => address.presence || "next free"}
        guarded(vm, actor, "vm.change_ip", details) do |current|
          host = host_for(current)
          old = IpPool.address_for(current.id) || raise Error.new("#{current.name} has no address in the IP pool, so there's nothing to change")
          if pending = IpPool.reserved_for(current.id)
            raise Error.new("#{current.name} still has #{pending.address} reserved from an earlier change. Check the jobs page and clear it by hand before trying again")
          end
          if address && IPv4.parse?(address) == IPv4.parse?(old.address)
            raise ValidationError.new("#{current.name} already uses #{old.address}")
          end
          alive = begin
            host.agent_ping(current.name)
          rescue Host::Error
            false
          end
          unless alive
            raise AgentDeadError.new("the guest agent on #{current.name} isn't answering, so the address can't be changed from here. open the web console for #{current.name}, change the network config by hand, and try again")
          end
          fresh = IpPool.reserve(host.id, current.id, address)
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
          Hotdish.db.writer.exec("UPDATE vms SET tailscale_ip = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", address, vm.id)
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
        Hotdish.db.writer.exec("UPDATE vms SET tailscale_device_id = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", device.id, vm.id)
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
          yaml = Netplan.render(vm.mac, fresh.address, fresh.prefix, fresh.gateway, fresh.dns)
          host.exec(vm.name, ["/bin/bash", "-c", DEMOTE_CLOUD_INIT_NETPLAN], timeout: 20.seconds)
          host.write_file(vm.name, Netplan::PATH, yaml, 0o600)
          reporter.phase("applying the network config")
          apply_netplan(host, vm.name, reporter)
          reporter.phase("waiting for #{fresh.address}")
          unless wait_for_address(host, vm.name, fresh.address)
            raise Error.new("#{vm.name} didn't show #{fresh.address} within #{address_timeout.total_seconds.to_i} seconds")
          end
          reporter.phase("updating the traffic filter")
          host.set_ip_filter(vm.name, vm.mac, fresh.address)
          IpPool.complete_change(old.id, fresh.id, vm.id)
          reporter.log("#{vm.name} now uses #{fresh.address}, and #{old.address} is released")
          Repo.publish_state(vm.id)
          Audit.record("vm.changed_ip", actor, vm.name, details)
        rescue error
          IpPool.release_address(fresh.id)
          restore_old_network(host, vm, old, reporter)
          Audit.record("vm.changed_ip", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
      end

      private def self.apply_netplan(host : Host, name : String, reporter : Jobs::Reporter) : Nil
        result = host.exec(name, ["netplan", "apply"], timeout: netplan_timeout)
        return if result.timed_out || result.success?
        raise Error.new("netplan apply failed on #{name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
      rescue error : Host::Error
        reporter.log("the VM dropped the connection while applying the network change, which is expected: #{error.message}")
      end

      private def self.wait_for_address(host : Host, name : String, address : String) : Bool
        deadline = Time.monotonic + address_timeout
        loop do
          interfaces = begin
            host.guest_interfaces(name)
          rescue Host::Error
            [] of HostTypes::GuestInterface
          end
          return true if interfaces.any? { |interface| interface.addresses.any? { |entry| IPv4.strip_prefix(entry) == address } }
          return false if Time.monotonic >= deadline
          sleep poll_interval
        end
      end

      private def self.restore_old_network(host : Host, vm : VM, old : IpPool::Address, reporter : Jobs::Reporter) : Nil
        yaml = Netplan.render(vm.mac, old.address, old.prefix, old.gateway, old.dns)
        host.write_file(vm.name, Netplan::PATH, yaml, 0o600)
        host.exec(vm.name, ["netplan", "apply"], timeout: netplan_timeout)
        reporter.log("put the old network config back for #{vm.name}")
      rescue error
        reporter.log("couldn't put the old network config back: #{error.message}")
      end
    end
  end
end
