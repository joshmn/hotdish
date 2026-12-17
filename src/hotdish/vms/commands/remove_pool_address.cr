module Hotdish
  module VMs
    module Commands
      class RemovePoolAddress
        def initialize(@address_id : Int64, @actor : Audit::Actor)
        end

        def call : Nil
          target = Hotdish.db.reader.query_one?("#{IpPool::ADDRESS_SELECT} WHERE i.id = ?", @address_id) { |rs| IpPool::Address.from_rs(rs) }
          raise NotFoundError.new("that address is gone") unless target
          host_id = Hotdish.db.reader.query_one("SELECT host_id FROM subnets WHERE id = ?", target.subnet_id, as: Int64)
          Hotdish.db.transaction do |conn|
            current = conn.query_one?("SELECT state FROM ips WHERE id = ?", @address_id, as: String)
            raise NotFoundError.new("that address is gone") unless current
            if current == "used" || current == "reserved"
              raise Error.new("#{target.address} is in use by a VM, so it can't be removed")
            end
            conn.exec("DELETE FROM ips WHERE id = ?", @address_id)
            remaining = conn.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ?", target.subnet_id).as(Int64)
            conn.exec("DELETE FROM subnets WHERE id = ?", target.subnet_id) if remaining == 0
          end
          Audit.record("ip_pool.remove_address", @actor, target.address, {"host_id" => host_id.to_s})
          Vlans.cleanup_unused(host_id, @actor)
        end
      end
    end
  end
end
