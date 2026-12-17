module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Capacity
          def storage_pool(host_id : Int64) : StoragePool?
            latest = Hotdish::Monitoring.store.capacity(host_id) || return
            cap = latest.capacity
            return if cap.disk_total_bytes <= 0
            StoragePool.new(cap.storage_path, cap.disk_total_bytes, {cap.disk_total_bytes - cap.disk_free_bytes, 0_i64}.max, cap.disk_allocated_virtual_bytes)
          end

          def address_summary(host_id : Int64) : AddressSummary?
            subnets = Hotdish::VMs::IpPool.subnets(host_id)
            return if subnets.empty?
            total = Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4", host_id).as(Int64).to_i32
            free = Hotdish::VMs::IpPool.free_count(host_id)
            v4, v6 = subnets.partition { |subnet| !subnet.ipv6? }
            AddressSummary.new(total - free, total, v4.map(&.cidr), v6.map(&.cidr))
          end

          def ranges_text(summary : AddressSummary) : String
            text = summary.ranges.size > 1 ? "#{summary.ranges[0..-2].join(", ")} and #{summary.ranges.last}" : summary.ranges.join
            return text if summary.ipv6.empty?
            six = summary.ipv6.join(", ")
            text.empty? ? six : "#{text}, plus #{six}"
          end
        end
      end
    end
  end
end
