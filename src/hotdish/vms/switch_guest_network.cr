module Hotdish
  module VMs
    class SwitchGuestNetwork
      def switch_network(host : Host, vm : VM, addresses : Array(IpPool::Address), reporter : Jobs::Reporter) : Nil
        profile = GuestOs.require!(vm, "switch its network settings")
        path = GuestOs.config_path(profile)
        dir = File.dirname(path)
        main = addresses.find(&.is_primary) || addresses.first? || raise Error.new("it has no addresses on record")
        answered = gateway_answers?(host, vm, main.gateway, 1)
        reporter.phase("switching #{vm.name}'s network settings, the old ones go to #{dir}.hotdish-backup")
        run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::BACKUP, "hotdish", dir, File.basename(path)])
        begin
          GuestNetworkUpdate.new.write_network(host, vm, addresses)
          GuestNetworkUpdate.new.apply_network(host, vm, reporter)
          raise Error.new("#{vm.name} didn't show #{main.address} with the new settings") unless GuestNetworkUpdate.new.wait_for_address(host, vm.name, main.address)
          raise Error.new("#{vm.name} couldn't reach its gateway #{main.gateway} with the new settings") if answered && !gateway_answers?(host, vm, main.gateway, Service::GATEWAY_TRIES)
          run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::DISABLE_CLOUD_INIT])
        rescue error : Error | Host::Error
          put_network_back(host, vm, profile, dir, error)
        end
      end

      private def put_network_back(host : Host, vm : VM, profile : OsProfiles::Profile, dir : String, cause : Exception) : NoReturn
        begin
          run_guest(host, vm, ["/bin/sh", "-c", GuestScripts::NetworkMigration::RESTORE, "hotdish", dir])
          result = GuestOs.apply_main(host, vm, profile, Service.netplan_timeout)
          raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.timed_out || result.success?
        rescue error : Error | Host::Error
          raise Error.new("#{cause.message}. Hot Dish couldn't put the old settings back either (#{error.message}), they're in #{dir}.hotdish-backup inside #{vm.name}")
        end
        raise Error.new("#{cause.message}, so its old ones are back")
      end

      private def gateway_answers?(host : Host, vm : VM, gateway : String, tries : Int32) : Bool
        return false if gateway.empty?
        tries.times do |attempt|
          sleep Service.poll_interval if attempt > 0
          answered = begin
            host.exec(vm.name, ["ping", "-c", "1", "-W", "2", gateway], timeout: 10.seconds).success?
          rescue Host::Error
            false
          end
          return true if answered
        end
        false
      end

      private def run_guest(host : Host, vm : VM, argv : Array(String)) : Nil
        result = host.exec(vm.name, argv, nil, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end
    end
  end
end
