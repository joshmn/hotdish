module Hotdish
  module VMs
    module Commands
      class RemoveSubnet
        def initialize(@id : Int64, @actor : Audit::Actor)
        end

        def call : Nil
          id = @id
          subnet = SubnetRepository.new.find_subnet?(id) || raise NotFoundError.new("that subnet is gone")
          Hotdish.db.transaction do |conn|
            in_use = conn.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ? AND state IN ('reserved', 'used')", id).as(Int64)
            if in_use > 0
              raise Error.new("#{subnet.cidr} still has #{in_use} address#{in_use == 1 ? "" : "es"} in use, so it can't be removed")
            end
            conn.exec("DELETE FROM subnets WHERE id = ?", id)
          end
          Audit.record("ip_pool.remove_subnet", @actor, subnet.cidr, {"host_id" => subnet.host_id.to_s})
          Vlans.cleanup_unused(subnet.host_id, @actor)
        end
      end
    end
  end
end
