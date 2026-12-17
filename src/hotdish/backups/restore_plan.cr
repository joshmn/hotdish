module Hotdish
  module Backups
    class RestorePlan
      record Details, name : String, manifest : Manifest, host : Host, source_host : String, vcpus : Int32, ram_mb : Int64, disk_gb : Int64, image_id : Int64, wanted_gb : Int64

      def initialize(@backup : Backup, @source : VMs::VM?, @new_name : String?, @host_id : Int64)
      end

      def call : Details
        new_name = @new_name
        source = @source
        name = (new_name || "").strip.downcase
        raise ValidationError.new("give the new VM a name") if name.empty?
        raise ValidationError.new(VMs::Names::RULES) unless Service.valid_name?(name)
        raise ValidationError.new("a VM named #{name} already exists") if VMs::Repo.find_by_name?(name)
        manifest = @backup.manifest.try { |text| Manifest.parse(text) } || raise Error.new("backup #{@backup.id} has no manifest")
        raise ValidationError.new("there's no host with id #{@host_id}") unless host_name?(@host_id)
        raise ValidationError.new(VMs::Intake.message(host_name?(@host_id).to_s)) unless VMs::Intake.accepts?(@host_id)
        host = BackupRequirements.new.online_host(@host_id)
        RestoreRequests.new.chain_for(@backup, host)
        source_host = host_name?(@backup.host_id) || "host #{@backup.host_id}"
        vcpus = source.try(&.vcpus.to_i) || manifest.extra["vcpus"]?.try(&.to_i?) || Settings.int("vm.vcpus")
        ram_mb = source.try(&.ram_mb.to_i64) || manifest.extra["ram_mb"]?.try(&.to_i64?) || Settings.int("vm.ram_mb").to_i64
        disk_gb = source.try(&.disk_gb.to_i64) || manifest.extra["disk_gb"]?.try(&.to_i64?) || Settings.int("vm.disk_gb").to_i64
        known_image = source.try(&.image_id) || manifest.image.try { |image| Hotdish.db.reader.query_one?("SELECT id FROM images WHERE name = ?", image, as: Int64) }
        image_id = known_image || Hotdish.db.reader.query_one("SELECT id FROM images ORDER BY id LIMIT 1", as: Int64)
        check_arch(@backup, known_image, source_host, host) unless @host_id == @backup.host_id
        wanted_gb = disk_gb + ManifestFacts.new.manifest_disks(@backup).sum(0_i64) { |entry| ManifestFacts.new.gb_for(entry.virtual_size) }
        reasons = VMs::Capacity.check(host, vcpus, ram_mb, wanted_gb)
        raise CapacityError.new(reasons.join(", ")) unless reasons.empty?
        cross = @host_id != @backup.host_id
        if cross && !host.restores_from_urls?
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup from another host")
        end
        RestoreRequests.new.data_disks_for(@backup, host)
        guest_network = GuestProfile.new.guest_network_for(image_id)
        if guest_network != OsProfiles::NETPLAN && !host.supports?("os_profiles")
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore this VM as a new one")
        end
        Details.new(name, manifest, host, source_host, vcpus, ram_mb, disk_gb, image_id, wanted_gb)
      end

      private def host_name?(host_id : Int64) : String?
        Hosts::Repo.name?(host_id)
      end

      private def check_arch(backup : Backup, image_id : Int64?, source_host : String, host : Host) : Nil
        arch = backup_arch(backup, image_id)
        raise ValidationError.new("can't tell which CPU architecture this backup is for, restore it on #{source_host} instead") unless arch
        return if arch == host.arch
        raise ValidationError.new("this backup is of a VM built for #{arch} but #{host.name} runs #{host.arch}, pick a host with the same architecture")
      end

      private def backup_arch(backup : Backup, image_id : Int64?) : String?
        from_image = image_id.try { |id| Hotdish.db.reader.query_one?("SELECT arch FROM images WHERE id = ?", id, as: String) }
        return from_image if from_image
        stored = Hotdish.db.reader.query_one?("SELECT arch FROM hosts WHERE id = ?", backup.host_id, as: String?).try(&.presence)
        stored || Hosts.get?(backup.host_id).try(&.arch)
      end
    end
  end
end
