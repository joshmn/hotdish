module Hotdish
  module VMs
    class DiskRepository
      def list(vm_id : Int64) : Array(Disks::Disk)
        Hotdish.db.reader.query_all("SELECT #{Disks::COLUMNS} FROM vm_disks WHERE vm_id = ? ORDER BY target, id", vm_id) { |rs| row(rs) }
      end

      def find?(vm_id : Int64, name : String) : Disks::Disk?
        Hotdish.db.reader.query_one?("SELECT #{Disks::COLUMNS} FROM vm_disks WHERE vm_id = ? AND name = ?", vm_id, name) { |rs| row(rs) }
      end

      def total_gb(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", vm_id, as: Int64)
      end

      def totals : Hash(Int64, Int64)
        Hotdish.db.reader.query_all("SELECT vm_id, SUM(size_gb) FROM vm_disks GROUP BY vm_id") { |rs| {rs.read(Int64), rs.read(Int64)} }.to_h
      end

      private def row(rs : DB::ResultSet) : Disks::Disk
        Disks::Disk.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(Int64))
      end
    end
  end
end
