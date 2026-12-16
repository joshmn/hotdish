module Hotdish
  module Firewalls
    module Commands
      class Assign
        def initialize(@vm : VMs::VM, @firewall_ids : Array(Int64), @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          current = VMs::Repo.find?(vm.id) || raise VMs::NotFoundError.new("#{vm.name} no longer exists")
          chosen = Queries::Assignment.new.resolve(@firewall_ids)
          raise Error.new("#{current.name} isn't ready yet. Wait for it to finish setting up") unless current.ready?
          raise Error.new(VMs::GuestNetwork.refusal(current.name, "put a firewall on it")) unless chosen.empty? || VMs::GuestNetwork.managed?(current.id)
          Hotdish.db.transaction { |conn| Repo.assign(conn, current.id, chosen.map(&.id)) }
          Audit.record("vm.firewall", @actor, current.name, {"firewalls" => chosen.map(&.name).join(", ")})
          ApplyJobs.new.enqueue(current.host_id, [current.id], @actor, "vm.firewall", current.id, force: true, subject: Jobs::Subject.vm(current.id, current.name))
        end
      end
    end
  end
end
