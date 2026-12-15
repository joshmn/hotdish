require "../vms/vm"
require "./errors"
require "./repo"
require "./netplan"
require "./guest_config"
require "../vms/guest_os"

module Hotdish
  module PrivateNetworks
    module Service
      NAME_PATTERN  = /\A[a-z][a-z0-9-]{0,30}\z/
      FIRST_HOST    =  10
      LAST_HOST     = 254
      APPLY_TIMEOUT = 45.seconds

      ALLOW_SCRIPT = GuestNet::Scripts::UFW_ALLOW
      DENY_SCRIPT  = GuestNet::Scripts::UFW_DENY

      @@reserved_addresses = {} of Int64 => Set(String)
      @@reserved_macs = Set(String).new
      @@mutex = Mutex.new

      def self.create(host_id : Int64, name : String, actor : Audit::Actor) : Network
        name = name.strip.downcase
        host_name = host_name_for(host_id)
        raise ValidationError.new("give the network a name") if name.empty?
        unless NAME_PATTERN.matches?(name)
          raise ValidationError.new("a network name starts with a letter and uses only lowercase letters, numbers and dashes, up to 31 characters")
        end
        raise ValidationError.new("#{host_name} already has a private network called #{name}") if Repo.find_by_name?(host_id, name)
        host = Hosts.get(host_id)
        network = begin
          Repo.insert(host_id, name)
        rescue error : SQLite3::Exception
          raise ValidationError.new("#{host_name} already has a private network called #{name}") if VMs.unique_violation?(error)
          raise error
        end
        details = {"id" => network.id.to_s, "host" => host_name, "cidr" => network.cidr}
        begin
          host.ensure_private_network(network.key)
        rescue error
          Repo.delete(network.id)
          Audit.record("private_network.create", actor, name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
        Audit.record("private_network.create", actor, name, details)
        network
      end

      def self.join(network : Network, vm : VMs::VM, actor : Audit::Actor) : Int64
        network = Repo.find!(network.id)
        host = Hosts.get(network.host_id)
        check_joinable!(host, network, vm)
        params = {"network" => network.name, "network_id" => network.id.to_s}
        Jobs.enqueue("private_network.join", host_id: network.host_id, actor: actor, vm_id: vm.id, vm_name: vm.name, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
          perform_join(network, vm, actor, reporter)
        end
      end

      def self.leave(network : Network, vm : VMs::VM, actor : Audit::Actor) : Int64
        raise NotFoundError.new("#{vm.name} isn't on #{network.name}") unless Repo.member?(network.id, vm.id)
        params = {"network" => network.name, "network_id" => network.id.to_s}
        Jobs.enqueue("private_network.leave", host_id: network.host_id, actor: actor, vm_id: vm.id, vm_name: vm.name, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
          perform_leave(network, vm, actor, reporter)
        end
      end

      def self.delete(network : Network, actor : Audit::Actor) : Int64
        Repo.find!(network.id)
        params = {"network" => network.name, "network_id" => network.id.to_s}
        Jobs.enqueue("private_network.delete", host_id: network.host_id, actor: actor, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
          perform_delete(network, actor, reporter)
        end
      end

      def self.check_joinable!(host : Host, network : Network, vm : VMs::VM) : Nil
        if vm.host_id != network.host_id
          raise RefusedError.new("#{vm.name} is on #{host_name_for(vm.host_id)}, but this network is on #{host_name_for(network.host_id)}. A private network only reaches VMs on the same host. To connect VMs across hosts, use Tailscale")
        end
        raise RefusedError.new("#{vm.name} is already on #{network.name}") if Repo.member?(network.id, vm.id)
        raise RefusedError.new("#{vm.name} isn't ready yet. Wait for it to finish setting up") unless vm.ready?
        raise RefusedError.new("#{vm.name} is moving to another host. Wait for the move to finish") if VMs::Moving.active?(vm.id)
        raise RefusedError.new(VMs::GuestOs.refusal(vm, "set up a private network inside it") + ".") unless VMs::GuestOs.profile_for(vm)
        running = host.domain(vm.name).try(&.state.up?) || false
        raise RefusedError.new("start #{vm.name} first. Hot Dish sets up the private address from inside the VM, so it has to be running") unless running
        raise RefusedError.new("#{vm.name} is running but its guest agent isn't answering. Give it a minute and try again") unless host.agent_ping(vm.name)
      end

      private def self.perform_join(network : Network, vm : VMs::VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"id" => network.id.to_s, "vm" => vm.name}
        audited("private_network.join", actor, network.name, details) do
          Repo.find!(network.id)
          vm = VMs::Repo.find?(vm.id) || raise NotFoundError.new("#{vm.name} was deleted")
          host = Hosts.get(network.host_id)
          check_joinable!(host, network, vm)
          address, mac = reserve(network)
          details["address"] = address
          attached = false
          written = false
          begin
            remember_card(reporter, mac)
            reporter.phase("adding a network card to #{vm.name}")
            host.ensure_private_network(network.key)
            host.attach_private_nic(vm.name, network.key, mac)
            attached = true
            reporter.check_cancelled!
            reporter.phase("giving #{vm.name} the address #{address}")
            profile = VMs::GuestOs.profile_for(vm) || raise RefusedError.new(VMs::GuestOs.refusal(vm, "set up a private network inside it"))
            GuestConfig.write(host, vm.name, profile, network, address, mac)
            written = true
            apply_private!(host, vm, profile, network)
            Repo.add_member(network.id, vm.id, address, mac)
            open_firewall(host, network, vm, profile, mac, reporter)
            reporter.log("#{vm.name} is on #{network.name} as #{address}")
          rescue error
            reporter.log("rolling back: #{error.message}")
            rollback(host, network, vm, mac, attached, written)
            Repo.remove_member(network.id, vm.id)
            raise error
          ensure
            release(network, address, mac)
          end
        end
      end

      private def self.remember_card(reporter : Jobs::Reporter, mac : String) : Nil
        job_id = reporter.as?(Jobs::DatabaseReporter).try(&.job_id) || return
        Hotdish.db.writer.exec("UPDATE jobs SET params = json_set(params, '$.mac', ?) WHERE id = ?", mac, job_id)
      end

      def self.settle_join(vm : VMs::VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        params = JSON.parse(job.params)
        mac = params["mac"]?.try(&.as_s?) || return
        network = params["network_id"]?.try(&.as_s?).try(&.to_i64?).try { |id| Repo.find?(id) } || return
        return if Repo.member?(network.id, vm.id)
        host = Hosts.get(job.host_id)
        return unless (host.domain(vm.name).try(&.macs) || [] of String).any? { |card| card.downcase == mac.downcase }
        rollback(host, network, vm, mac, attached: true, written: true)
        reporter.log("#{vm.name} never finished joining #{network.name}, so Hot Dish took the network card off again. Add it again to retry")
      rescue error : Host::Error
        reporter.log("couldn't check #{vm.name} for a leftover network card: #{error.message}")
      end

      private def self.perform_leave(network : Network, vm : VMs::VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"id" => network.id.to_s, "vm" => vm.name}
        audited("private_network.leave", actor, network.name, details) do
          member = Repo.member?(network.id, vm.id) || raise NotFoundError.new("#{vm.name} isn't on #{network.name}")
          host = Hosts.get(network.host_id)
          details["address"] = member.address
          reporter.phase("taking #{vm.name} off #{network.name}")
          clean_guest(host, network, vm, reporter, apply: true)
          host.detach_private_nic(vm.name, member.mac)
          Repo.remove_member(network.id, vm.id)
          reporter.log("#{vm.name} is no longer on #{network.name}")
        end
      end

      private def self.perform_delete(network : Network, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"id" => network.id.to_s}
        audited("private_network.delete", actor, network.name, details) do
          host = Hosts.get(network.host_id)
          stuck = [] of String
          Repo.members(network.id).each do |member|
            reporter.check_cancelled!
            vm = VMs::Repo.find?(member.vm_id)
            unless vm
              Repo.remove_member(network.id, member.vm_id)
              next
            end
            Jobs.with_vm_lock(host.id, vm.name) do
              reporter.phase("taking #{vm.name} off #{network.name}")
              begin
                clean_guest(host, network, vm, reporter, apply: false)
                host.detach_private_nic(vm.name, member.mac)
                Repo.remove_member(network.id, vm.id)
              rescue error
                reporter.log("couldn't take #{vm.name} off: #{error.message}")
                stuck << vm.name
              end
            end
          end
          raise Error.new("couldn't take #{stuck.join(", ")} off #{network.name}, so the network was kept. Try again once they're reachable.") unless stuck.empty?
          reporter.phase("removing #{network.name}")
          host.remove_private_network(network.key)
          Repo.delete(network.id)
        end
      end

      private def self.clean_guest(host : Host, network : Network, vm : VMs::VM, reporter : Jobs::Reporter, apply : Bool) : Nil
        profile = VMs::GuestOs.profile_for(vm)
        unless profile
          reporter.log("Hot Dish can't change the network inside #{vm.name}, so remove its private address by hand")
          return
        end
        up = host.domain(vm.name).try(&.state.up?) || false
        unless up && host.agent_ping(vm.name)
          reporter.log("#{vm.name} isn't running or its guest agent isn't answering, so #{GuestConfig.path(profile, network)} stays in the VM")
          return
        end
        host.exec(vm.name, GuestConfig.remove_command(profile, network), timeout: 30.seconds)
        close_firewall(host, network, vm, profile, reporter)
        apply_private!(host, vm, profile, network) if apply && GuestConfig.reapply_after_remove?(profile)
      rescue error : Host::Error | Error
        reporter.log("couldn't clean up inside #{vm.name}: #{error.message}")
      end

      private def self.open_firewall(host : Host, network : Network, vm : VMs::VM, profile : OsProfiles::Profile, mac : String, reporter : Jobs::Reporter) : Nil
        label = GuestConfig.interface_label(profile, network)
        result = host.exec(vm.name, GuestConfig.open_firewall_command(profile, network, mac), timeout: 30.seconds)
        if result.success?
          reporter.log("opened the firewall on #{vm.name} for #{label}") if result.stdout.includes?("allowed")
        else
          reporter.log("couldn't open the firewall on #{vm.name} for #{label}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
        end
      rescue error : Host::Error
        reporter.log("couldn't open the firewall on #{vm.name} for #{network.interface}: #{error.message}")
      end

      private def self.close_firewall(host : Host, network : Network, vm : VMs::VM, profile : OsProfiles::Profile, reporter : Jobs::Reporter) : Nil
        command = GuestConfig.close_firewall_command(profile, network)
        return unless command
        host.exec(vm.name, command, timeout: 30.seconds)
      rescue error : Host::Error
        reporter.log("couldn't remove the firewall rule for #{network.interface} on #{vm.name}: #{error.message}")
      end

      private def self.apply_private!(host : Host, vm : VMs::VM, profile : OsProfiles::Profile, network : Network) : Nil
        result = host.exec(vm.name, GuestConfig.apply_command(profile, network), timeout: APPLY_TIMEOUT)
        return if result.success?
        reason = result.timed_out ? "it timed out" : (result.stderr.strip.presence || "exit #{result.exit_code}")
        tool = profile.network_manager? ? "NetworkManager" : "netplan apply"
        raise Error.new("#{tool} failed on #{vm.name}: #{reason}")
      end

      private def self.rollback(host : Host, network : Network, vm : VMs::VM, mac : String, attached : Bool, written : Bool) : Nil
        if written
          profile = VMs::GuestOs.profile_for(vm)
          begin
            host.exec(vm.name, profile ? GuestConfig.remove_command(profile, network) : ["rm", "-f", network.netplan_path], timeout: 30.seconds)
          rescue error
            Log.warn { "couldn't remove the private network settings from #{vm.name}: #{error.message}" }
          end
        end
        return unless attached
        begin
          host.detach_private_nic(vm.name, mac)
        rescue error
          Log.warn { "couldn't detach the private card from #{vm.name}: #{error.message}" }
        end
      end

      private def self.reserve(network : Network) : {String, String}
        @@mutex.synchronize do
          held = @@reserved_addresses[network.id]? || Set(String).new
          used = Repo.used_addresses(network.id) | held
          address = (FIRST_HOST..LAST_HOST).map { |host| "#{network.base}.#{host}" }.find { |candidate| !used.includes?(candidate) }
          raise RefusedError.new("#{network.name} has no free addresses left") unless address
          mac = loop do
            candidate = random_mac
            break candidate unless @@reserved_macs.includes?(candidate) || Repo.mac_taken?(candidate)
          end
          held << address
          @@reserved_addresses[network.id] = held
          @@reserved_macs << mac
          {address, mac}
        end
      end

      private def self.release(network : Network, address : String, mac : String) : Nil
        @@mutex.synchronize do
          @@reserved_addresses[network.id]?.try(&.delete(address))
          @@reserved_macs.delete(mac)
        end
      end

      private def self.random_mac : String
        "52:54:00:" + Random::Secure.random_bytes(3).map { |byte| byte.to_s(16).rjust(2, '0') }.join(":")
      end

      private def self.host_name_for(host_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String) || raise NotFoundError.new("that host doesn't exist")
      end

      private def self.audited(action : String, actor : Audit::Actor, target : String, details : Hash(String, String), & : ->) : Nil
        yield
        Audit.record(action, actor, target, details)
      rescue error
        Audit.record(action, actor, target, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      end
    end
  end
end
