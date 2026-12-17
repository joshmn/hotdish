require "../service"
require "../guest_network"
require "../guest_os"
require "../guest_scripts/network_migration"
require "../limits"
require "../../private_networks"
require "../../firewalls"
require "./guest"

module Hotdish
  module VMs
    module Service
      GATEWAY_TRIES = 5

      def self.take_network(vm : VM, actor : Audit::Actor) : Int64
        guarded(vm, actor, "vm.take_network_requested") do |current|
          raise ValidationError.new("Hot Dish already runs #{current.name}'s network settings") if GuestNetwork.managed?(current.id)
          GuestOs.require!(current, "take over its network settings")
          host = host_for(current)
          ensure_agent!(host, current, "Hot Dish can't take over its network settings")
          refuse_other_networks!(host, current)
          enqueue_claimed("vm.take_network", host, current.id, current.name, actor, {} of String => String) do |reporter|
            run_take_network(host, current, actor, reporter)
          end
        end
      end

      private def self.refuse_other_networks!(host : Host, vm : VM) : Nil
        own = PrivateNetworks::Repo.memberships(vm.id).map(&.mac.downcase)
        cards = (host.domain(vm.name).try(&.macs) || [] of String).map(&.downcase).reject { |mac| own.includes?(mac) }
        if cards.size > 1
          raise ValidationError.new("#{vm.name} has #{cards.size} network cards, and Hot Dish would only write settings for the main one. Leave its network settings as they are")
        end
        known = IpPool.addresses_for(vm.id).compact_map { |entry| IPv6.normalize_any(entry.address) }
        extra = host.guest_interfaces(vm.name).select { |interface| interface.mac.try(&.downcase) == vm.mac.downcase }
          .flat_map(&.addresses).compact_map { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) }
          .reject { |entry| IPv6.link_local?(entry) || known.includes?(entry) }
        return if extra.empty?
        raise ValidationError.new("#{vm.name} also uses #{extra.join(", ")}, which Hot Dish doesn't have on record and would cut off. Leave its network settings as they are, or remove #{extra.size == 1 ? "that address" : "those addresses"} inside it first")
      end

      private def self.run_take_network(host : Host, vm : VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        switch_network(host, vm, IpPool.addresses_for(vm.id), reporter)
        GuestNetwork.take(vm.id)
        protect(host, vm, reporter)
        Firewalls::Service.after_create(vm.id, reporter)
        Audit.record("vm.take_network", actor, vm.name)
        reporter.log("hot dish runs #{vm.name}'s network settings now")
      rescue error
        Audit.record("vm.take_network", actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
        raise error
      end

      def self.settle_take_network(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        host = Hosts.get(job.host_id)
        if GuestNetwork.managed?(vm.id)
          protect(host, vm, reporter)
          Firewalls::Service.after_create(vm.id, reporter)
          reporter.log("hot dish already ran #{vm.name}'s network settings, so it locked its traffic to its addresses again")
          return
        end
        return unless Jobs.phases(job.id).any?(&.phase.starts_with?("switching"))
        profile = GuestOs.profile_for(vm) || return
        dir = File.dirname(GuestOs.config_path(profile))
        unless host.domain(vm.name).try(&.state.up?) && host.agent_ping(vm.name)
          reporter.log("#{vm.name} isn't running or its guest agent isn't answering, so its old network settings stay in #{dir}.hotdish-backup inside it. Take over its network again once it's running")
          return
        end
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::NetworkMigration::PUT_BACK, "hotdish", dir], nil, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
        return unless result.stdout.includes?("restored")
        applied = GuestOs.apply_main(host, vm, profile, netplan_timeout)
        raise Error.new(applied.stderr.strip.presence || "exit #{applied.exit_code}") unless applied.timed_out || applied.success?
        reporter.log("put #{vm.name}'s old network settings back, take over its network again to retry")
      rescue error : Error | Host::Error
        reporter.log("couldn't put #{vm.name}'s old network settings back: #{error.message}. They're in #{dir}.hotdish-backup inside it")
      end

      private def self.switch_network(host : Host, vm : VM, addresses : Array(IpPool::Address), reporter : Jobs::Reporter) : Nil
        profile = GuestOs.require!(vm, "switch its network settings")
        path = GuestOs.config_path(profile)
        dir = File.dirname(path)
        main = addresses.find(&.is_primary) || addresses.first? || raise Error.new("it has no addresses on record")
        answered = gateway_answers?(host, vm, main.gateway, 1)
        reporter.phase("switching #{vm.name}'s network settings, the old ones go to #{dir}.hotdish-backup")
        run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::BACKUP, "hotdish", dir, File.basename(path)])
        begin
          write_network(host, vm, addresses)
          apply_network(host, vm, reporter)
          raise Error.new("#{vm.name} didn't show #{main.address} with the new settings") unless wait_for_address(host, vm.name, main.address)
          raise Error.new("#{vm.name} couldn't reach its gateway #{main.gateway} with the new settings") if answered && !gateway_answers?(host, vm, main.gateway, GATEWAY_TRIES)
          run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::DISABLE_CLOUD_INIT])
        rescue error : Error | Host::Error
          put_network_back(host, vm, profile, dir, error)
        end
      end

      private def self.put_network_back(host : Host, vm : VM, profile : OsProfiles::Profile, dir : String, cause : Exception) : NoReturn
        begin
          run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::RESTORE, "hotdish", dir])
          result = GuestOs.apply_main(host, vm, profile, netplan_timeout)
          raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.timed_out || result.success?
        rescue error : Error | Host::Error
          raise Error.new("#{cause.message}. Hot Dish couldn't put the old settings back either (#{error.message}), they're in #{dir}.hotdish-backup inside #{vm.name}")
        end
        raise Error.new("#{cause.message}, so its old ones are back")
      end

      private def self.gateway_answers?(host : Host, vm : VM, gateway : String, tries : Int32) : Bool
        return false if gateway.empty?
        tries.times do |attempt|
          sleep poll_interval if attempt > 0
          answered = begin
            host.exec(vm.name, ["ping", "-c", "1", "-W", "2", gateway], timeout: 10.seconds).success?
          rescue Host::Error
            false
          end
          return true if answered
        end
        false
      end

      private def self.run_guest(host : Host, vm : VM, argv : Array(String)) : Nil
        result = host.exec(vm.name, argv, nil, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end

      private def self.protect(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        if GuestNetwork.managed?(vm.id)
          addresses = IpPool.addresses_for(vm.id).map(&.address)
          guest_step(vm.name, "lock its traffic to its addresses", reporter) { host.set_ip_filter(vm.name, vm.mac, addresses) }
        end
        limits = Limits.for(vm.id)
        guest_step(vm.name, "apply your speed limits", reporter) { host.set_vm_limits(vm.name, vm.mac, limits) } if host.sets_vm_limits? && !limits.none?
      end

      private def self.guest_step(name : String, what : String, reporter : Jobs::Reporter, & : -> _) : Nil
        yield
      rescue error : Error | Host::Error
        reporter.log("couldn't #{what} on #{name}, do it by hand: #{error.message}")
      end
    end
  end
end
