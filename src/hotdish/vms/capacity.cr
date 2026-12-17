require "./errors"

module Hotdish
  module VMs
    module Capacity
      GIB = 1024_i64 * 1024 * 1024

      def self.lock : Mutex
        Hotdish.application.capacity_lock
      end

      def self.check(host : Host, vcpus : Int32, ram_mb : Int64, disk_gb : Int64, scratch_bytes : Int64 = 0_i64) : Array(String)
        queued = pending(host.id, host)
        evaluate(host.capacity, vcpus, ram_mb, disk_gb, scratch_bytes, queued: queued)
      end

      record Pending, vcpus : Int32, ram_mb : Int64, disk_gb : Int64 do
        def +(other : Pending) : Pending
          Pending.new(vcpus + other.vcpus, ram_mb + other.ram_mb, disk_gb + other.disk_gb)
        end
      end

      def self.pending(host_id : Int64, host : Host? = nil) : Pending
        created = Hotdish.db.reader.query_one(
          "SELECT COALESCE(SUM(v.vcpus), 0), COALESCE(SUM(v.ram_mb), 0), COALESCE(SUM(v.disk_gb + COALESCE((SELECT SUM(d.size_gb) FROM vm_disks d WHERE d.vm_id = v.id), 0)), 0) " \
          "FROM vms v WHERE v.host_id = ? AND v.status = 'provisioning' AND v.uuid IS NULL",
          host_id
        ) { |rs| Pending.new(rs.read(Int64).to_i32, rs.read(Int64), rs.read(Int64)) }
        moving = Hotdish.db.reader.query_one(
          "SELECT COALESCE(SUM(v.vcpus), 0), COALESCE(SUM(v.ram_mb), 0), COALESCE(SUM(v.disk_gb + COALESCE((SELECT SUM(d.size_gb) FROM vm_disks d WHERE d.vm_id = v.id), 0)), 0) " \
          "FROM vm_moves m JOIN vms v ON v.id = m.vm_id WHERE m.target_host_id = ? AND m.state = 'running' AND v.host_id != m.target_host_id",
          host_id
        ) { |rs| Pending.new(rs.read(Int64).to_i32, rs.read(Int64), rs.read(Int64)) }
        created + moving + Backups::DrillSize.pending(host_id, host)
      end

      def self.evaluate(cap : HostTypes::Capacity, vcpus : Int32, ram_mb : Int64, disk_gb : Int64, scratch_bytes : Int64 = 0_i64, host_id : Int64? = nil, queued : Pending? = nil) : Array(String)
        reasons = [] of String
        queued ||= pending(host_id) if host_id
        if queued
          cap = HostTypes::Capacity.new(
            cap.storage_path, cap.disk_total_bytes, cap.disk_free_bytes,
            cap.disk_allocated_virtual_bytes + queued.disk_gb * GIB,
            cap.memory_total_mb, cap.memory_allocated_mb + queued.ram_mb,
            cap.cpu_count, cap.vcpus_allocated + queued.vcpus, cap.scratch_free_bytes
          )
        end
        check_disk(cap, disk_gb, reasons) if disk_gb > 0
        check_scratch(cap, scratch_bytes, reasons) if scratch_bytes > 0
        check_ram(cap, ram_mb, reasons) if ram_mb > 0
        check_vcpus(cap, vcpus, reasons) if vcpus > 0
        reasons
      end

      def self.free_ram_mb(cap : HostTypes::Capacity) : Int64
        cap.memory_total_mb - cap.memory_allocated_mb
      end

      def self.disk_limit_bytes(cap : HostTypes::Capacity) : Int64
        overcommit = Settings.float("capacity.disk_overcommit")
        min_free_percent = Settings.float("capacity.disk_min_free_percent")
        floor = (cap.disk_total_bytes * min_free_percent / 100.0).to_i64
        ((cap.disk_total_bytes - floor) * overcommit).floor.to_i64
      end

      def self.ram_limit_mb(cap : HostTypes::Capacity) : Int64
        reserve = Settings.int("capacity.ram_reserve_mb").to_i64
        ((cap.memory_total_mb - reserve) * Settings.float("capacity.ram_overcommit")).floor.to_i64
      end

      def self.vcpu_limit(cap : HostTypes::Capacity) : Int32
        (cap.cpu_count * Settings.float("capacity.vcpu_ratio")).floor.to_i32
      end

      private def self.check_disk(cap : HostTypes::Capacity, disk_gb : Int64, reasons : Array(String)) : Nil
        overcommit = Settings.float("capacity.disk_overcommit")
        min_free_percent = Settings.float("capacity.disk_min_free_percent")
        limit = disk_limit_bytes(cap)
        wanted = cap.disk_allocated_virtual_bytes + disk_gb * GIB
        return if wanted <= limit
        reasons << "not enough disk: #{gb(cap.disk_allocated_virtual_bytes)} GB is already handed out to VM disks, and adding #{disk_gb} GB would pass the #{gb(limit)} GB limit " \
                   "(#{gb(cap.disk_total_bytes)} GB total, #{min_free_percent.to_i}% kept free, #{overcommit}x overcommit)"
      end

      private def self.check_scratch(cap : HostTypes::Capacity, scratch_bytes : Int64, reasons : Array(String)) : Nil
        return if scratch_bytes <= cap.scratch_free_bytes
        reasons << "not enough scratch space: needs #{gb(scratch_bytes)} GB, only #{gb(cap.scratch_free_bytes)} GB free"
      end

      private def self.check_ram(cap : HostTypes::Capacity, ram_mb : Int64, reasons : Array(String)) : Nil
        reserve = Settings.int("capacity.ram_reserve_mb").to_i64
        overcommit = Settings.float("capacity.ram_overcommit")
        limit = ram_limit_mb(cap)
        return if cap.memory_allocated_mb + ram_mb <= limit
        reasons << "not enough RAM: #{cap.memory_allocated_mb} MB is already allocated, and adding #{ram_mb} MB would pass the #{limit} MB limit " \
                   "(#{cap.memory_total_mb} MB total, #{reserve} MB held back for the host, #{overcommit}x overcommit)"
      end

      private def self.check_vcpus(cap : HostTypes::Capacity, vcpus : Int32, reasons : Array(String)) : Nil
        ratio = Settings.float("capacity.vcpu_ratio")
        limit = vcpu_limit(cap)
        return if cap.vcpus_allocated + vcpus <= limit
        reasons << "not enough vCPUs: #{cap.vcpus_allocated} are already allocated, and adding #{vcpus} would pass the limit of #{limit} " \
                   "(#{cap.cpu_count} cores at #{ratio}:1)"
      end

      private def self.gb(bytes : Int64) : String
        (bytes / GIB.to_f).round(1).to_s
      end
    end
  end
end
