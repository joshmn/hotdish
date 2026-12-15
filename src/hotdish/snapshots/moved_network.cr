require "../vms/service"
require "../vms/guest_os"
require "../guest_net/keyfile"

module Hotdish
  module Snapshots
    module MovedNetwork
      class_property agent_wait : Time::Span = 3.minutes
      class_property poll_interval : Time::Span = 2.seconds
      class_property apply_timeout : Time::Span = 60.seconds

      def self.moved_after?(vm_id : Int64, created_at : Int64) : Bool
        Hotdish.db.reader.query_one(
          "SELECT COUNT(*) FROM vm_moves WHERE vm_id = ? AND state = 'done' AND COALESCE(finished_at, created_at) >= ?", vm_id, created_at, as: Int64
        ) > 0
      end

      def self.restore(host : Host, vm : VMs::VM, created_at : Int64, reporter : Jobs::Reporter) : Nil
        return unless moved_after?(vm.id, created_at)
        current = VMs::Repo.find?(vm.id) || return
        addresses = VMs::IpPool.addresses_for(current.id)
        return if addresses.empty?
        words = addresses.map { |entry| "#{entry.address}/#{entry.prefix}" }.join(" and ")
        profile = VMs::GuestOs.profile_for(current)
        unless profile
          reporter.log("#{current.name} was rolled back to a snapshot from before it moved to #{host.name}, so the network settings inside it are the old ones. Set #{words} from its Console")
          return
        end
        unless running?(host, current.name)
          reporter.log("#{current.name} was rolled back to a snapshot from before it moved to #{host.name}, so the network settings inside it are the old ones. It's off, so Hot Dish couldn't write the new ones. Start it and set #{words} from its Console")
          return
        end
        reporter.phase("writing #{current.name}'s network settings for #{host.name}")
        unless wait_for_agent(host, current.name)
          reporter.log("#{current.name}'s guest agent didn't answer within #{agent_wait.total_minutes.to_i} minutes, so the network settings inside it are still the ones from before the move. Set #{words} from its Console")
          return
        end
        host.exec(current.name, ["/bin/bash", "-c", cleanup_command(profile)], timeout: 20.seconds)
        VMs::GuestOs.write_main(host, current, profile, addresses)
        begin
          result = VMs::GuestOs.apply_main(host, current, profile, apply_timeout)
          unless result.timed_out || result.success?
            raise VMs::Error.new("it didn't take them (#{result.stderr.strip.presence || "exit #{result.exit_code}"})")
          end
        rescue error : Host::Error
          reporter.log("the guest dropped the connection while applying the network settings, which is normal: #{error.message}")
        end
        reporter.log("wrote #{words} into #{current.name}'s network settings, since the snapshot predates its move to #{host.name}")
      rescue error : Host::Error | VMs::Error
        reporter.log("couldn't write #{vm.name}'s network settings after the rollback: #{error.message}. Set them from its Console")
      end

      private def self.cleanup_command(profile : OsProfiles::Profile) : String
        if profile.network_manager?
          "rm -f #{GuestNet::Keyfile::DIRECTORY}/hotdish-private-*.nmconnection"
        else
          "rm -f /etc/netplan/60-hotdish-private-*.yaml"
        end
      end

      private def self.running?(host : Host, name : String) : Bool
        host.domain(name).try(&.state.running?) || false
      rescue Host::Error
        false
      end

      private def self.wait_for_agent(host : Host, name : String) : Bool
        deadline = Time.instant + agent_wait
        loop do
          alive = begin
            host.agent_ping(name)
          rescue Host::Error
            false
          end
          return true if alive
          return false if Time.instant >= deadline
          sleep poll_interval
        end
      end
    end
  end
end
