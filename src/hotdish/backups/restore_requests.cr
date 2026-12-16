module Hotdish
  module Backups
    class RestoreRequests
      def drill_request(vm : VMs::VM, backup : Backup, host : Host, name : String) : HostTypes::RestoreRequest
        target = S3Targets.for_host(backup.host_id)
        vcpus, ram_mb = DrillSize.for(vm)
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::Drill, vm.name, name, backup.object_prefix, target, Keys.age_identity, nil, vcpus, ram_mb, GuestProfile.new.osinfo(vm.image_id), Settings.string("host.virt_type"), *ManifestFacts.new.expected(backup), wait_for_agent: GuestProfile.new.expects_agent?(vm.id, vm.image_id))
        request = request.copy_with(chain: chain_for(backup, host))
        with_data_disks(request, backup, host)
      end

      def new_request(vm : VMs::VM, backup : Backup, host : Host, address : VMs::IpPool::Address, ipv6 : VMs::IpPool::Address?) : HostTypes::RestoreRequest
        source = backup.vm_id.try { |id| VMs::Repo.find?(id) }
        manifest = backup.manifest.try { |text| Manifest.parse(text) } || raise Error.new("backup #{backup.id} has no manifest")
        cross = host.id != backup.host_id
        target = S3Targets.for_host(backup.host_id)
        bridge = Hotdish.db.reader.query_one?("SELECT bridge FROM hosts WHERE id = ?", host.id, as: String?).try(&.presence) || Settings.string("host.bridge")
        extras = VMs::IpPool.addresses_for(vm.id).reject { |entry| entry.id == address.id || entry.id == ipv6.try(&.id) }
        network = VMs::Networking.network_spec(bridge, vm.mac, address, ipv6, extras.reject(&.ipv6?) + extras.select(&.ipv6?))
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::AsNew, backup.vm_name, vm.name, backup.object_prefix, cross ? nil : target, Keys.age_identity, network, vm.vcpus.to_i, vm.ram_mb.to_i64, GuestProfile.new.restore_osinfo(source, manifest, vm.image_id), Settings.string("host.virt_type"), *ManifestFacts.new.expected(backup), guest_network: GuestProfile.new.guest_network_for(vm.image_id), wait_for_agent: GuestProfile.new.expects_agent?(source.try(&.id), vm.image_id))
        request = request.copy_with(chain: chain_for(backup, host))
        data_disks = data_disks_for(backup, host)
        data_disks.empty? ? request : request.copy_with(data_disks: data_disks)
      end

      def in_place_request(vm : VMs::VM, backup : Backup, host : Host) : HostTypes::RestoreRequest
        target = S3Targets.for_host(backup.host_id)
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::InPlace, vm.name, vm.name, backup.object_prefix, target, Keys.age_identity, nil, vm.vcpus.to_i, vm.ram_mb.to_i64, GuestProfile.new.osinfo(vm.image_id), Settings.string("host.virt_type"), *ManifestFacts.new.expected(backup), wait_for_agent: GuestProfile.new.expects_agent?(vm.id, vm.image_id))
        have = Hotdish.db.reader.query_all("SELECT name FROM vm_disks WHERE vm_id = ?", vm.id, as: String)
        missing = ManifestFacts.new.manifest_disks(backup).map(&.name).reject { |disk| have.includes?(disk) }
        unless missing.empty?
          raise Error.new("this backup has #{missing.size == 1 ? "a disk" : "disks"} called #{missing.join(", ")} that #{vm.name} no longer has, so it can't be restored in place, restore it as a new VM instead")
        end
        request = request.copy_with(chain: chain_for(backup, host))
        with_data_disks(request, backup, host)
      end

      private def with_data_disks(request : HostTypes::RestoreRequest, backup : Backup, host : Host) : HostTypes::RestoreRequest
        disks = data_disks_for(backup, host)
        disks.empty? ? request : request.copy_with(data_disks: disks)
      end

      def data_disks_for(backup : Backup, host : Host) : Array(HostTypes::RestoreDisk)
        disks = ManifestFacts.new.restore_disks(backup)
        if !disks.empty? && !host.data_disks_ready?
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup with extra disks")
        end
        disks
      end

      def chain_for(backup : Backup, host : Host) : Array(HostTypes::ChainPiece)
        pieces = Chain.earlier_pieces(backup)
        return pieces if pieces.empty? || host.backup_chains?
        raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup that builds on earlier backups")
      end
    end
  end
end
