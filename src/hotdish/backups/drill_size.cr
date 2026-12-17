module Hotdish
  module Backups
    module DrillSize
      def self.pending(host_id : Int64, host : Host?) : VMs::Capacity::Pending
        empty = VMs::Capacity::Pending.new(0, 0_i64, 0_i64)
        reservations = DrillRepository.new.reservations(host_id)
        return empty if reservations.empty?
        defined = host.try(&.list_domains.map(&.name)) if reservations.any? { |_, _, name| name }
        reservations.sum(empty) do |vm_id, backup_id, name|
          next empty if name && defined.try(&.includes?(name))
          vm = VMs::Repo.find?(vm_id) || next empty
          backup = backup_id.try { |id| Store.backup(id) }
          resources(vm, backup)
        end
      end

      def self.resources(vm : VMs::VM, backup : Backup?) : VMs::Capacity::Pending
        vcpus, ram_mb = self.for(vm)
        disk_gb = vm.disk_gb.to_i64
        if backup
          facts = ManifestFacts.new
          disk_gb += facts.manifest_disks(backup).sum(0_i64) { |entry| facts.gb_for(entry.virtual_size) }
        end
        VMs::Capacity::Pending.new(vcpus, ram_mb, disk_gb)
      end

      def self.for(vm : VMs::VM) : {Int32, Int64}
        { {vm.vcpus.to_i, 2}.min, {vm.ram_mb.to_i64, 2048_i64}.min }
      end
    end
  end
end
