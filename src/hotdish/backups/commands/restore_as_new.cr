require "../restore_plan"
require "../restore_addresses"

module Hotdish
  module Backups
    module Commands
      class RestoreAsNew
        def initialize(@backup : Backup, @source : VMs::VM?, @new_name : String?, @actor : Audit::Actor, @host_id : Int64, @picked : String?)
        end

        def call : Int64
          source = @source
          plan = RestorePlan.new(@backup, source, @new_name, @host_id).call
          name, host, manifest = plan.name, plan.host, plan.manifest
          image_id, source_host = plan.image_id, plan.source_host
          mac = fresh_mac
          notes = "restored from #{@backup.vm_name} backup #{Naming.timestamp(@backup.started_time)}"
          vm_id = VMs::Capacity.lock.synchronize do
            reasons = VMs::Capacity.check(host, plan.vcpus, plan.ram_mb, plan.wanted_gb)
            raise CapacityError.new(reasons.join(", ")) unless reasons.empty?
            row = VMs::Repository::NewVM.new(
              host_id: @host_id, name: name, mac: mac, image_id: image_id,
              vcpus: plan.vcpus, ram_mb: plan.ram_mb, disk_gb: plan.disk_gb,
              baseline: source ? source.baseline : true, protected: source ? source.protected : true,
              script_id: source.try(&.script_id), notes: notes
            )
            VMs::Repository.new(Hotdish.db.writer).insert(row)
          end
          Hotdish.db.writer.exec(Schedule::INSERT_SQL, vm_id)
          username = source.try(&.username).presence || VMs::Images.find?(image_id).try { |image| VMs::Images.username_for(image) } || Settings.string("vm.username")
          Hotdish.db.writer.exec("UPDATE vms SET username = ? WHERE id = ?", username, vm_id)
          Hotdish.db.writer.exec("UPDATE vms SET created_with = ? WHERE id = ?", VMs::CreatedWith.snapshot(@host_id), vm_id)
          if source.nil? && (saved = manifest.extra["limits"]?)
            VMs::Limits.save(vm_id, VMs::Limits.parse(saved))
          end
          if source
            VMs::Limits.copy(source.id, vm_id)
            Hotdish.db.writer.exec("INSERT INTO vm_scripts (vm_id, script_id, position) SELECT ?, script_id, position FROM vm_scripts WHERE vm_id = ?", vm_id, source.id)
          end
          RestoreInventory.new.record_restored_disks(vm_id, @backup)
          if source
            Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = COALESCE((SELECT s.formatted FROM vm_disks s WHERE s.vm_id = ? AND s.name = vm_disks.name), 0) WHERE vm_id = ?", source.id, vm_id)
          end
          address, ipv6 = RestoreAddresses.new(@host_id, source, @picked).reserve(vm_id, host, mac, manifest)
          if provider_mac = address.provider_mac
            mac = provider_mac.downcase
            Hotdish.db.writer.exec("UPDATE vms SET mac = ? WHERE id = ?", mac, vm_id)
          end
          if (from = source) && Service::ISO_IMAGE_NAMES.includes?(Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", image_id, as: String) || "")
            Hotdish.db.writer.exec(<<-SQL, vm_id, from.id)
              INSERT OR IGNORE INTO vm_iso_installs (vm_id, iso_id, iso_name, drivers_iso_id, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, ejected_at)
              SELECT ?, NULL, iso_name, NULL, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, unixepoch() FROM vm_iso_installs WHERE vm_id = ?
              SQL
          end
          hosts = {"source_host" => source_host, "target_host" => host.name}
          Audit.record("backup.restore", @actor, target: "vm:#{name}", details: {"backup_id" => @backup.id.to_s, "mode" => "new", "source" => @backup.vm_name, "ip" => address.address, "ipv6" => ipv6.try(&.address) || ""}.merge(hosts))
          address_id = address.id
          ipv6_id = ipv6.try(&.id)
          params = {"backup_id" => @backup.id.to_s, "mode" => "new", "source" => @backup.vm_name, "address_id" => address_id.to_s}.merge(hosts)
          ipv6_id.try { |id| params["ipv6_id"] = id.to_s }
          backup_id = @backup.id
          Jobs.enqueue("restore", host_id: @host_id, actor: @actor, vm_id: vm_id, vm_name: name, params: params, subject: Jobs::Subject.backup(@backup.id, @backup.vm_name, @backup.started_at), slots: [@host_id]) do |reporter|
            Commands::RunRestoreAsNew.new(vm_id, name, backup_id, address, ipv6, @actor, reporter).call
          end
        end

        private def fresh_mac : String
          loop do
            mac = MacAddress.random
            return mac unless MacAddress.taken?(Hotdish.db.reader, mac)
          end
        end
      end
    end
  end
end
