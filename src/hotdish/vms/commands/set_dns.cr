module Hotdish
  module VMs
    module Commands
      class SetDns
        def initialize(@vm : VM, @entries : Array(String), @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          list = VmDns.parse(@entries)
          wanted = list.empty? ? nil : list
          details = {"dns" => wanted.try(&.join(",")) || "address range"}
          Service.guarded(vm, @actor, "vm.dns_requested", details) do |current|
            raise ValidationError.new("#{current.name} already uses those DNS servers, so there's nothing to change") if wanted == VmDns.for(current.id)
            GuestNetwork.require!(current, "change its DNS servers")
            profile = GuestOs.require!(current, "change its DNS servers")
            host = Service.host_for(current)
            unless host.domain(current.name).try(&.state.up?)
              raise Error.new("#{current.name} isn't running. Hot Dish writes DNS servers into the VM through its guest agent, so start it first")
            end
            addresses = IpPool.addresses_for(current.id)
            raise Error.new("#{current.name} has no addresses in the IP pool, so Hot Dish has no network settings to write for it") if addresses.empty?
            Service.enqueue_claimed("vm.dns", host, current.id, current.name, @actor, details) do |reporter|
              run_set_dns(host, current, profile, addresses, wanted, @actor, reporter)
            end
          end
        end

        private def run_set_dns(host : Host, vm : VM, profile : OsProfiles::Profile, addresses : Array(IpPool::Address), wanted : Array(String)?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          servers = VmDns.effective(addresses, wanted)
          begin
            reporter.phase("writing the network config")
            GuestOs.write_main(host, vm, profile, addresses, wanted)
            reporter.phase("applying the network config")
            GuestNetworkUpdate.new.apply_network(host, vm, reporter)
            Hotdish.db.writer.exec("UPDATE vms SET dns = ?, updated_at = unixepoch() WHERE id = ?", wanted.try(&.join(",")), vm.id)
            reporter.log(wanted ? "#{vm.name} now uses #{servers.join(", ")} for DNS" : "#{vm.name} is back on its address range's DNS servers: #{servers.join(", ")}")
            Repo.publish_state(vm.id)
            Audit.record("vm.dns", actor, vm.name, {"dns" => wanted.try(&.join(",")) || "address range"})
          rescue error
            GuestNetworkUpdate.new.restore_network(host, vm, addresses, reporter)
            Audit.record("vm.dns", actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
            raise error
          end
        end
      end
    end
  end
end
