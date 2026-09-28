require "./backups"
require "./naming"
require "./manifest"
require "./job_info"
require "./domain_xml"
require "./backup_xml"
require "./virsh"
require "./child"
require "./hashing_writer"
require "./transfer"
require "./disk"
require "./qemu_img"
require "./netplan"
require "./restore_network"
require "./mac"
require "./hooks"
require "./checkpoints"
require "../local_host/traffic_control"
require "../disk_owner"
require "../rescue_state"

module Hotdish
  module Backups
    module LocalPipeline
      RESTORING_SUFFIX = ".restoring"
      PREVIOUS_SUFFIX  = ".pre-restore"
      DRILL_NETWORK    = "hotdish-drill"
      DRILL_BRIDGE     = "hdrill0"

      def self.backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
        started = Time.instant
        vm = request.vm_name
        prefix = request.object_prefix
        raise Error.new("#{prefix.inspect} isn't a valid backup prefix, not backing up") unless Naming.valid_prefix?(prefix)
        raise Error.new(RescueState.refusal(vm, "backing it up")) if RescueState.active?(vm)
        prepare_scratch
        clean_stale_scratch(vm)
        client = S3::Client.new(request.s3)
        created_at = Time.utc
        scratch = Naming.scratch_file(vm, created_at)
        made = nil.as(String?)
        copied = false
        decided = false
        extra_scratch = {} of String => String
        begin
          reporter.phase("preparing")
          live = Virsh.live?(vm)
          domain_xml = Virsh.dumpxml(vm)
          disk = DomainXml.primary_disk(domain_xml, Paths.disk(vm))
          data_disks = DomainXml.data_disks(domain_xml, disk)
          data_disks.each { |data| extra_scratch[data.target] = Naming.data_disk_scratch(vm, created_at, data.name) }
          unless data_disks.empty?
            reporter.log("also backing up #{data_disks.size} extra #{data_disks.size == 1 ? "disk" : "disks"}: #{data_disks.map(&.name).join(", ")}")
          end
          data_states = data_disks.map { |data| Checkpoints::DiskState.new(data.name, data.target, data.path, Virsh.capacity(vm, data.target)) }
          capacity = ensure_scratch_space(vm, disk, reporter, data_states.sum(0_i64, &.virtual_size))
          reporter.check_cancelled!
          decision = Checkpoints.decide(request, live, domain_xml, disk, capacity, client, reporter, data_states)
          decided = true
          parent = decision.parent
          if live
            made = decision.checkpoint
            loop do
              begin
                copy_live(vm, domain_xml, disk, scratch, reporter, extra_scratch, parent.try(&.checkpoint), made)
                break
              rescue ex : Virsh::BeginFailed
                File.delete?(scratch)
                extra_scratch.each_value { |path| File.delete?(path) }
                Checkpoints.drop_all(vm, reporter)
                if parent
                  reporter.log("libvirt couldn't start a changes-only backup (#{ex.message}), taking a full backup instead")
                  parent = nil
                elsif made
                  reporter.log("libvirt couldn't start a backup with a checkpoint (#{ex.message}), taking a full backup with no checkpoint")
                  made = nil
                else
                  raise ex
                end
              end
            end
          else
            reclaim_disks(vm)
            copy_offline(disk, scratch, reporter)
            data_disks.each do |data|
              copy_offline(DomainXml::Disk.new("disk", data.target, data.path), extra_scratch[data.target], reporter)
            end
          end
          reporter.check_cancelled!
          if parent
            QemuImg.detach(scratch)
            extra_scratch.each_value { |path| QemuImg.detach(path) }
          end
          image = QemuImg.info(scratch)
          if parent && image.virtual_size != parent.virtual_size
            raise Error.new("the disk is #{image.virtual_size} bytes but the backup it builds on was #{parent.virtual_size}, this backup couldn't be restored so it wasn't kept")
          end
          copied = true
          source_bytes = File.size(scratch)
          if parent
            reporter.log("copied #{Backups.human_bytes(source_bytes)} of changes from a #{Backups.human_bytes(image.virtual_size)} disk")
          else
            reporter.log("copied #{Backups.human_bytes(source_bytes)} from a #{Backups.human_bytes(image.virtual_size)} disk")
          end
          reporter.phase("compress, encrypt and upload")
          uploaded = Transfer.upload_file(client, scratch, prefix + Naming::DISK_OBJECT, request.age_recipient, reporter)
          reporter.check_cancelled!
          entries = data_disks.map do |data|
            upload_data_disk(client, prefix, data, extra_scratch[data.target], request.age_recipient, reporter, parent.try { |found| found.pieces.last?.try(&.disk(data.name)) }, !parent.nil?)
          end
          client.put(prefix + Naming::DOMAIN_OBJECT, domain_xml)
          reporter.phase("checking uploaded size")
          remote_size = client.head(prefix + Naming::DISK_OBJECT)
          unless remote_size == uploaded.upload.bytes
            raise Error.new("uploaded #{uploaded.upload.bytes} bytes but the bucket lists #{remote_size.inspect}")
          end
          entries.each do |entry|
            reported = client.head(prefix + entry.object)
            raise Error.new("uploaded #{entry.size_bytes} bytes of #{entry.name} but the bucket lists #{reported.inspect}") unless reported == entry.size_bytes
          end
          reporter.log("the bucket lists #{remote_size} bytes, which matches what was uploaded")
          manifest = Manifest.build(request, uploaded.upload, image.virtual_size, source_bytes, created_at, inferred_extra(domain_xml, image.virtual_size), made, parent, entries)
          text = manifest.to_text
          client.put(prefix + Naming::MANIFEST_OBJECT, text)
          reporter.log("backup uploaded to #{prefix}")
          if checkpoint = made
            Checkpoints.settle(vm, checkpoint, prefix, disk.source || Paths.disk(vm), manifest.piece(prefix), parent, created_at, reporter, data_states)
          end
          HostTypes::BackupResult.new(prefix, uploaded.upload.bytes, uploaded.upload.sha256, (Time.instant - started).total_milliseconds.to_i64, text)
        rescue ex
          discard_remote(client, prefix, reporter)
          forget_checkpoint(vm, decided, made, copied, reporter)
          raise ex
        ensure
          File.delete?(scratch)
          extra_scratch.each_value { |path| File.delete?(path) }
        end
      end

      private def self.upload_data_disk(client : S3::Client, prefix : String, data : DomainXml::DataDisk, scratch : String, recipient : String, reporter : Jobs::Reporter, before : HostTypes::ChainDisk? = nil, changes : Bool = false) : Manifest::DiskEntry
        image = QemuImg.info(scratch)
        if changes
          earlier = before || raise Error.new("the backup this one builds on has no copy of the disk #{data.name}, this backup couldn't be restored so it wasn't kept")
          unless image.virtual_size == earlier.virtual_size
            raise Error.new("the disk #{data.name} is #{image.virtual_size} bytes but the backup it builds on was #{earlier.virtual_size}, this backup couldn't be restored so it wasn't kept")
          end
        end
        source_bytes = File.size(scratch)
        if changes
          reporter.log("copied #{Backups.human_bytes(source_bytes)} of changes from the #{Backups.human_bytes(image.virtual_size)} disk #{data.name}")
        else
          reporter.log("copied #{Backups.human_bytes(source_bytes)} from the #{Backups.human_bytes(image.virtual_size)} disk #{data.name}")
        end
        object = Naming.data_disk_object(data.name)
        reporter.phase("compress, encrypt and upload #{data.name}")
        uploaded = Transfer.upload_file(client, scratch, prefix + object, recipient, reporter)
        reporter.check_cancelled!
        File.delete?(scratch)
        Manifest::DiskEntry.new(data.name, data.target, object, uploaded.upload.bytes, uploaded.upload.sha256, image.virtual_size, source_bytes)
      end

      def self.inferred_extra(domain_xml : String, virtual_size : Int64) : Hash(String, String)
        extra = {} of String => String
        facts = DomainXml.facts(domain_xml)
        facts.vcpus.try { |count| extra["vcpus"] = count.to_s }
        facts.memory_mb.try { |mb| extra["ram_mb"] = mb.to_s }
        facts.osinfo.try { |id| extra["osinfo"] = id }
        gib = 1024_i64 * 1024 * 1024
        extra["disk_gb"] = {(virtual_size + gib - 1) // gib, 1_i64}.max.to_s
        extra
      rescue Error
        {} of String => String
      end

      def self.restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
        prefix = request.object_prefix
        raise Error.new("#{prefix.inspect} isn't a valid backup prefix, not restoring from it") unless Naming.valid_prefix?(prefix)
        raise Error.new("no recorded checksum for #{prefix}, not restoring data the panel can't verify") if request.expected_sha256.empty? || request.expected_size_bytes <= 0
        check_data_disks(request)
        Dir.mkdir_p(Paths.scratch)
        client = restore_source(request, reporter)
        reporter.phase("checking backup")
        client.head(prefix + Naming::MANIFEST_OBJECT) || raise NotFound.new("#{prefix} has no manifest, so the backup never finished")
        identity = write_identity(request.age_identity)
        begin
          case request.mode
          in .in_place? then restore_in_place(request, client, identity, reporter)
          in .as_new?   then restore_as_new(request, client, identity, reporter)
          in .drill?    then restore_drill(request, client, identity, reporter)
          end
        ensure
          File.delete?(identity)
        end
      end

      def self.restore_source(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : S3::Client | S3::UrlReader
        if urls = request.urls
          missing = (Naming::RESTORE_OBJECTS + request.data_disks.map(&.object)).reject { |name| urls.objects.has_key?(name) }
          raise Error.new("the panel didn't send download links for these objects: #{missing.join(", ")}") unless missing.empty?
          unsent = request.chain.count do |piece|
            !urls.pieces.has_key?(piece.object_prefix) ||
              request.data_disks.any? { |disk| !urls.piece_objects[piece.object_prefix]?.try(&.has_key?(Naming.data_disk_object(disk.name))) }
          end
          raise Error.new("the panel didn't send download links for #{unsent} earlier #{unsent == 1 ? "backup" : "backups"} in the chain") unless unsent == 0
          reporter.log("downloading through links from the panel, good until #{Time.unix(urls.expires_at).to_s("%Y-%m-%d %H:%M UTC")}")
          S3::UrlReader.new(urls, request.object_prefix)
        elsif target = request.s3
          S3::Client.new(target)
        else
          raise Error.new("the panel didn't say where to download this backup from, it sent neither download links nor bucket details")
        end
      end

      private def self.copy_live(vm : String, domain_xml : String, disk : DomainXml::Disk, scratch : String, reporter : Jobs::Reporter, extra : Hash(String, String) = {} of String => String, incremental : String? = nil, checkpoint : String? = nil) : Nil
        xml_path = File.join(Paths.scratch, "#{vm}-backup.xml")
        checkpoint_path = checkpoint.try { File.join(Paths.scratch, "#{vm}-checkpoint.xml") }
        disks = DomainXml.disks(domain_xml)
        File.write(xml_path, BackupXml.build(disks, {disk.target => scratch}.merge(extra), incremental), perm: 0o600)
        if checkpoint && checkpoint_path
          File.write(checkpoint_path, BackupXml.checkpoint(checkpoint, disks, disk, extra.keys), perm: 0o600)
        end
        reporter.phase("freeze")
        needs_thaw = false
        thawed = true
        begun = false
        begin
          needs_thaw = Virsh.freeze(vm, reporter)
          Virsh.backup_begin(vm, xml_path, checkpoint_path)
          begun = true
        ensure
          thawed = Virsh.thaw(vm, reporter) if needs_thaw
          File.delete?(xml_path)
          checkpoint_path.try { |path| File.delete?(path) }
          unless thawed
            message = "couldn't thaw #{vm} after three tries, its filesystems may still be frozen"
            reporter.log(message)
            Hooks.alert.call("backup_failed", "vm:#{vm}", message)
            Virsh.job_abort(vm) if begun
          end
        end
        raise Error.new("couldn't thaw #{vm} after three tries, its filesystems may still be frozen") unless thawed
        reporter.phase("copy")
        finished = false
        begin
          wait_for_copy(vm, scratch, reporter, !incremental.nil?)
          extra.each_value { |path| raise Error.new("the libvirt backup job finished but didn't leave a file for #{File.basename(path)}") unless File.exists?(path) }
          finished = true
        ensure
          Virsh.job_abort(vm) if begun && !finished
        end
        take_copy(scratch)
        extra.each_value { |path| take_copy(path) }
      end

      SCRATCH_MODE = 0o711

      private def self.prepare_scratch : Nil
        Dir.mkdir_p(Paths.scratch)
        File.chmod(Paths.scratch, SCRATCH_MODE) unless File.info(Paths.scratch).permissions.value == SCRATCH_MODE
      end

      private def self.reclaim_disks(vm : String) : Nil
        DiskOwner.reclaim(vm)
      rescue error : DiskOwner::Error
        raise Error.new(error.message)
      end

      private def self.take_copy(scratch : String) : Nil
        result = Shell.run("sudo", ["-n", Paths.helper, "own-backup-copy", scratch], timeout: Virsh::QUICK)
        return if result.success?
        detail = result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")) || "no output"
        raise Error.new("libvirt left the copy owned by root and the root helper couldn't give it to hotdish: #{detail}")
      end

      private def self.wait_for_copy(vm : String, scratch : String, reporter : Jobs::Reporter, incremental : Bool = false) : Nil
        lost = 0
        started = Time.instant
        loop do
          if reporter.cancelled?
            Virsh.job_abort(vm)
            wait_for_job_end(vm)
            reporter.check_cancelled!
          end
          info = Virsh.job_info(vm)
          if info.nil?
            lost += 1
            raise Error.new("libvirt stopped reporting the backup job on #{vm}") if lost >= 5
          else
            lost = 0
            if info.active?
              elapsed = (Time.instant - started).total_seconds
              done = info.processed
              rate = done && elapsed > 0 ? (done / elapsed).to_i64 : nil
              reporter.progress("copy", info.percent, done, info.total, rate)
            else
              confirm_completed(vm, incremental)
              break
            end
          end
          sleep Tools.poll_interval
        end
        raise Error.new("the libvirt backup job finished but didn't leave a file") unless File.exists?(scratch)
      end

      private def self.confirm_completed(vm : String, incremental : Bool = false) : Nil
        outcome = Virsh.job_info(vm, completed: true) || raise Error.new("couldn't read how the backup job on #{vm} ended from libvirt")
        raise Error.new("libvirt reported that the backup job failed") if outcome.failed?
        raise Error.new("libvirt cancelled the backup job") if outcome.cancelled?
        raise Error.new("libvirt didn't report the backup job as completed (it said #{outcome.job_type})") unless outcome.completed?
        processed = outcome.processed
        total = outcome.total
        return if incremental && (total.nil? || total == 0) && (processed.nil? || processed == 0)
        unless processed && total && total > 0 && processed == total
          raise Error.new("the backup job ended having processed #{processed.inspect} of #{total.inspect} bytes")
        end
      end

      private def self.wait_for_job_end(vm : String) : Nil
        30.times do
          info = Virsh.job_info(vm)
          return if info.nil? || !info.active?
          sleep Tools.poll_interval
        end
      end

      private def self.copy_offline(disk : DomainXml::Disk, scratch : String, reporter : Jobs::Reporter) : Nil
        source = disk.source || raise Error.new("the disk in the domain XML has no source file")
        reporter.log("VM is off, copying the disk directly")
        reporter.phase("copy")
        total = File.size(source)
        started = Time.instant
        child = Child.new("qemu-img", Tools.qemu_img, ["convert", "-f", "qcow2", "-O", "qcow2", source, scratch], Process::Redirect::Close, Process::Redirect::Close)
        begin
          until child.exited?
            if reporter.cancelled?
              child.terminate
              child.wait
              reporter.check_cancelled!
            end
            written = File.exists?(scratch) ? File.size(scratch) : 0_i64
            elapsed = (Time.instant - started).total_seconds
            reporter.progress("copy", bytes_done: written, bytes_total: total, rate: elapsed > 0 ? (written / elapsed).to_i64 : nil)
            sleep Tools.poll_interval
          end
          failure = child.failure
          raise failure if failure
        ensure
          child.terminate
          child.close
        end
      end

      private def self.ensure_scratch_space(vm : String, disk : DomainXml::Disk, reporter : Jobs::Reporter, extra_bytes : Int64 = 0_i64) : Int64
        primary = Virsh.capacity(vm, disk.target)
        capacity = primary + extra_bytes
        free = Disk.free_bytes(Paths.scratch)
        if free < capacity
          raise CapacityError.new("the host needs #{Backups.human_bytes(capacity)} free to copy the disks of #{vm} before uploading them, and only #{Backups.human_bytes(free)} is free")
        end
        reporter.log("scratch space has #{Backups.human_bytes(free)} free, the disks need #{Backups.human_bytes(capacity)}")
        primary
      end

      private def self.forget_checkpoint(vm : String, decided : Bool, made : String?, copied : Bool, reporter : Jobs::Reporter) : Nil
        return unless decided
        if copied
          made.try { |name| Virsh.checkpoint_delete(vm, name) }
        else
          Checkpoints.drop_all(vm, reporter)
        end
      rescue ex
        reporter.log("couldn't clean up the checkpoints of #{vm}: #{ex.message}")
      end

      private def self.clean_stale_scratch(vm : String) : Nil
        pattern = /\A#{Regex.escape(vm)}-(\d{8}T\d{6}Z(-[a-z][a-z0-9]{0,11})?\.qcow2|backup\.xml|checkpoint\.xml)\z/
        Dir.each_child(Paths.scratch) do |entry|
          File.delete?(File.join(Paths.scratch, entry)) if entry.matches?(pattern)
        end
      end

      private def self.discard_remote(client : S3::Client, prefix : String, reporter : Jobs::Reporter) : Nil
        client.delete_prefix(prefix)
      rescue ex
        reporter.log("couldn't delete the partial upload under #{prefix}: #{ex.message}")
      end

      private def self.write_identity(identity : String) : String
        path = File.join(Paths.scratch, "identity-#{Random::Secure.hex(8)}")
        File.write(path, identity.ends_with?("\n") ? identity : identity + "\n", perm: 0o600)
        path
      end

      PIECE_SUFFIX = ".piece"

      record Layer, prefix : String, object : String, sha256 : String, size_bytes : Int64, virtual_size : Int64, source_bytes : Int64

      private def self.fetch_disk(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, destination : String, reporter : Jobs::Reporter) : String
        if request.incremental?
          pieces = request.chain + [request.target_piece]
          check_pieces(pieces, request.expected_virtual_size)
          layers = pieces.map { |piece| Layer.new(piece.object_prefix, Naming::DISK_OBJECT, piece.sha256, piece.size_bytes, piece.virtual_size, piece.source_bytes) }
          return fetch_chain(client, request, identity, destination, reporter, layers, request.expected_virtual_size, nil)
        end
        fetch_object(client, request, identity, destination, reporter, Naming::DISK_OBJECT, request.expected_sha256, request.expected_size_bytes, request.expected_virtual_size, request.expected_source_bytes, nil)
      end

      private def self.fetch_data_disk(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, disk : HostTypes::RestoreDisk, destination : String, reporter : Jobs::Reporter) : String
        if request.incremental?
          layers = data_disk_layers(request, disk)
          return fetch_chain(client, request, identity, destination, reporter, layers, disk.virtual_size, disk.name)
        end
        fetch_object(client, request, identity, destination, reporter, disk.object, disk.sha256, disk.size_bytes, disk.virtual_size, disk.source_bytes, disk.name)
      end

      def self.data_disk_layers(request : HostTypes::RestoreRequest, disk : HostTypes::RestoreDisk) : Array(Layer)
        layers = request.chain.map do |piece|
          found = piece.disk(disk.name) || raise Error.new("the earlier backup at #{piece.object_prefix} has no copy of the disk #{disk.name}, so this backup can't be restored")
          if found.sha256.empty? || found.size_bytes <= 0
            raise Error.new("no recorded checksum for the disk #{disk.name} in #{piece.object_prefix}, not restoring data the panel can't verify")
          end
          raise Error.new("the backups in this chain have different sizes for the disk #{disk.name}, so it can't be restored") unless found.virtual_size == disk.virtual_size
          Layer.new(piece.object_prefix, Naming.data_disk_object(disk.name), found.sha256, found.size_bytes, found.virtual_size, found.source_bytes)
        end
        layers << Layer.new(request.object_prefix, disk.object, disk.sha256, disk.size_bytes, disk.virtual_size, disk.source_bytes)
      end

      def self.check_data_disks(request : HostTypes::RestoreRequest) : Nil
        request.data_disks.each do |disk|
          raise Error.new("#{disk.name.inspect} isn't a disk name Hot Dish uses") unless disk.name.matches?(DomainXml::DATA_DISK_NAME)
          raise Error.new("#{disk.object.inspect} isn't an object name Hot Dish writes for a disk") unless disk.object.matches?(Naming::DATA_DISK_OBJECT)
          raise Error.new("no recorded checksum for the disk #{disk.name}, not restoring data the panel can't verify") if disk.sha256.empty? || disk.size_bytes <= 0
        end
        names = request.data_disks.map(&.name)
        raise Error.new("the backup lists the same extra disk twice") unless names.uniq.size == names.size
      end

      private def self.fetch_object(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, destination : String, reporter : Jobs::Reporter, object : String, sha256 : String, size_bytes : Int64, virtual_size : Int64, source_bytes : Int64, label : String?) : String
        directory = File.dirname(destination)
        Dir.mkdir_p(directory)
        needed = (source_bytes * 1.1).to_i64
        free = Disk.free_bytes(directory)
        what = label ? "the restored disk #{label}" : "the restored disk"
        if free < needed
          raise CapacityError.new("#{directory} has #{Backups.human_bytes(free)} free but #{what} needs #{Backups.human_bytes(needed)}")
        end
        restoring = destination + RESTORING_SUFFIX
        File.delete?(restoring)
        begin
          reporter.phase(label ? "download, decrypt and decompress #{label}" : "download, decrypt and decompress")
          result = Transfer.download_file(client, request.object_prefix + object, restoring, identity, reporter)
          unless result.sha256 == sha256
            raise Error.new("checksum mismatch#{label ? " on #{label}" : ""}: the download is #{result.sha256} but the panel recorded #{sha256}")
          end
          unless result.bytes == size_bytes
            raise Error.new("downloaded #{result.bytes} bytes#{label ? " of #{label}" : ""} but the panel recorded #{size_bytes}")
          end
          reporter.log(label ? "the checksum of #{label} matches the panel's record" : "the checksum matches the panel's record")
          reporter.phase("checking the image")
          QemuImg.verify_qcow2(restoring, virtual_size)
          restoring
        rescue ex
          File.delete?(restoring)
          raise ex
        end
      end

      private def self.fetch_chain(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, destination : String, reporter : Jobs::Reporter, layers : Array(Layer), virtual_size : Int64, label : String?) : String
        directory = File.dirname(destination)
        Dir.mkdir_p(directory)
        what = label ? "the disk #{label}" : "the disk"
        needed = (layers.sum(&.source_bytes) * 1.1).to_i64 + layers.max_of(&.source_bytes)
        free = Disk.free_bytes(directory)
        if free < needed
          raise CapacityError.new("#{directory} has #{Backups.human_bytes(free)} free but rebuilding #{what} from #{layers.size} backups needs #{Backups.human_bytes(needed)}")
        end
        restoring = destination + RESTORING_SUFFIX
        piece_path = destination + PIECE_SUFFIX
        File.delete?(restoring)
        File.delete?(piece_path)
        begin
          reporter.log("#{label ? "the disk #{label} in " : ""}this backup builds on #{layers.size - 1} earlier #{layers.size == 2 ? "backup" : "backups"}, so all #{layers.size} get restored in order, oldest first")
          layers.each_with_index do |layer, index|
            reporter.check_cancelled!
            step = " (#{index + 1} of #{layers.size})"
            step = " of #{label}#{step}" if label
            into = index == 0 ? restoring : piece_path
            reporter.phase("download, decrypt and decompress#{step}")
            source = layer.prefix == request.object_prefix ? client : piece_reader(request, client, layer.prefix, layer.object)
            result = Transfer.download_file(source, layer.prefix + layer.object, into, identity, reporter)
            named = label ? "#{label} in #{layer.prefix}" : layer.prefix
            unless result.sha256 == layer.sha256
              raise Error.new("checksum mismatch on #{named}: the download is #{result.sha256} but the panel recorded #{layer.sha256}")
            end
            unless result.bytes == layer.size_bytes
              raise Error.new("downloaded #{result.bytes} bytes of #{named} but the panel recorded #{layer.size_bytes}")
            end
            reporter.log("the checksum of #{named} matches the panel's record")
            reporter.phase("checking the image#{step}")
            QemuImg.verify_qcow2(into, layer.virtual_size)
            next if index == 0
            reporter.phase("applying changes#{step}")
            QemuImg.stack(piece_path, restoring)
            QemuImg.commit(piece_path)
            File.delete?(piece_path)
          end
          reporter.phase(label ? "checking the rebuilt disk #{label}" : "checking the rebuilt disk")
          QemuImg.check(restoring)
          QemuImg.verify_qcow2(restoring, virtual_size)
          reporter.log("rebuilt #{what} from #{layers.size} backups")
          restoring
        rescue ex
          File.delete?(restoring)
          File.delete?(piece_path)
          raise ex
        end
      end

      def self.check_pieces(pieces : Array(HostTypes::ChainPiece), virtual_size : Int64) : Nil
        prefixes = pieces.map(&.object_prefix)
        raise Error.new("the backup chain lists the same backup twice, so it can't be restored") unless prefixes.uniq.size == prefixes.size
        pieces.each do |piece|
          raise Error.new("#{piece.object_prefix.inspect} isn't a valid backup prefix, not restoring from it") unless Naming.valid_prefix?(piece.object_prefix)
          if piece.sha256.empty? || piece.size_bytes <= 0
            raise Error.new("no recorded checksum for #{piece.object_prefix}, not restoring data the panel can't verify")
          end
          unless piece.virtual_size == virtual_size
            raise Error.new("the backups in this chain have different disk sizes, so it can't be restored")
          end
        end
      end

      private def self.piece_reader(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader, prefix : String, object : String) : S3::Client | S3::UrlReader
        urls = request.urls
        return client unless urls
        url = object == Naming::DISK_OBJECT ? urls.pieces[prefix]? : urls.piece_objects[prefix]?.try(&.[object]?)
        link = url || raise Error.new("the panel didn't send a download link for #{object} in the earlier backup at #{prefix}")
        S3::UrlReader.new(HostTypes::RestoreUrls.new({object => link}, urls.expires_at), prefix)
      end

      private def self.restore_in_place(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader, identity : String, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        domain_xml = Virsh.dumpxml(name)
        disk = DomainXml.primary_disk(domain_xml, Paths.disk(name))
        path = disk.source || raise Error.new("#{name} has no disk file to restore over")
        raise Error.new("#{name}'s disk #{path} is missing, so it can't be restored in place. Restore it as a new VM instead") unless File.exists?(path)
        current = DomainXml.data_disks(domain_xml, disk)
        data_paths = request.data_disks.map do |data|
          found = current.find { |item| item.name == data.name }
          unless found && File.exists?(found.path)
            raise Error.new("the backup has a disk called #{data.name} that #{name} no longer has, so it can't be restored in place. Restore it as a new VM instead")
          end
          found.path
        end
        left_alone = current.reject { |item| request.data_disks.any? { |data| data.name == item.name } }
        unless left_alone.empty?
          reporter.log("#{left_alone.map(&.name).join(", ")} isn't in this backup, leaving it as it is")
        end
        swaps = [path] + data_paths
        swaps.each do |item|
          previous = item + PREVIOUS_SUFFIX
          if File.exists?(previous)
            raise Error.new("#{previous} is left over from an earlier restore. Check it, then move or delete it before restoring again")
          end
        end
        fetched = [] of String
        begin
          fetched << fetch_disk(client, request, identity, path, reporter)
          request.data_disks.each_with_index do |data, index|
            fetched << fetch_data_disk(client, request, identity, data, data_paths[index], reporter)
          end
        rescue ex
          fetched.each { |item| File.delete?(item) }
          raise ex
        end
        swapped = [] of String
        begin
          reporter.check_cancelled!
          Checkpoints.invalidate(name, "the disk is being replaced by a restore", reporter)
          reporter.phase("stopping vm")
          stop_domain(name, reporter)
          swaps.each_with_index do |item, index|
            File.rename(item, item + PREVIOUS_SUFFIX)
            swapped << item
            File.rename(fetched[index], item)
          end
          reporter.phase("starting vm")
          Virsh.start(name)
          maybe_wait_for_agent(request, name, reporter)
        rescue ex
          fetched.each { |item| File.delete?(item) }
          roll_back(name, swapped, ex, reporter) unless swapped.empty?
          raise ex
        end
        swaps.each { |item| File.delete?(item + PREVIOUS_SUFFIX) }
        reporter.log("restored #{name} in place, the old disk is deleted")
      end

      private def self.roll_back(name : String, paths : Array(String), cause : ::Exception, reporter : Jobs::Reporter) : Nil
        reporter.log("the restore of #{name} failed (#{cause.message}), putting the old disk back")
        Virsh.destroy(name)
        paths.each do |path|
          File.delete?(path)
          File.rename(path + PREVIOUS_SUFFIX, path)
        end
        started = Virsh.run(["start", name], Virsh::SLOW)
        unless started.success?
          detail = started.stderr.strip.lines.last? || "no output"
          raise Error.new("the restore of #{name} failed (#{cause.message}) and the old disk is back at #{paths.first}, but #{name} wouldn't start: #{detail}")
        end
        reporter.log("the old disk is back and #{name} started again")
      end

      private def self.restore_as_new(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader, identity : String, reporter : Jobs::Reporter) : Nil
        network = request.network || raise Error.new("restoring as a new VM needs a network")
        name = request.target_vm_name
        disk = Paths.disk(name)
        refuse_existing(name, disk)
        refuse_existing_data(request)
        begin
          restoring = fetch_disk(client, request, identity, disk, reporter)
          reporter.check_cancelled!
          File.rename(restoring, disk)
          fetch_data_disks(client, request, identity, reporter)
          reporter.phase("resetting identity")
          reset_identity(name, disk, network, request.guest_network, reporter)
          reporter.phase("creating the vm")
          interface = DomainXml::Interface.new("bridge", network.bridge, network.address.includes?(":") ? nil : network.address)
          define_and_start(request, client, network.mac, interface, true, reporter)
          maybe_wait_for_agent(request, name, reporter)
          reporter.log("restored #{request.source_vm_name} as the new VM #{name}")
        rescue ex
          reporter.log("the restore failed, removing #{name}")
          discard_domain(name, disk, request)
          raise ex
        end
      end

      private def self.restore_drill(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader, identity : String, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        disk = Paths.disk(name)
        refuse_existing(name, disk)
        refuse_existing_data(request)
        begin
          ensure_drill_network(reporter)
          restoring = fetch_disk(client, request, identity, disk, reporter)
          reporter.check_cancelled!
          File.rename(restoring, disk)
          fetch_data_disks(client, request, identity, reporter)
          reporter.phase("creating the drill vm")
          interface = DomainXml::Interface.new("network", DRILL_NETWORK)
          define_and_start(request, client, Mac.random, interface, false, reporter)
          maybe_wait_for_agent(request, name, reporter)
          reporter.log("drill VM #{name} booted and the guest agent answered")
        ensure
          reporter.log("removing drill VM #{name}")
          discard_domain(name, disk, request)
        end
      end

      private def self.refuse_existing(name : String, disk : String) : Nil
        raise Error.new("libvirt already has a domain named #{name}") if Virsh.exists?(name)
        raise Error.new("#{disk} is already there") if File.exists?(disk)
      end

      private def self.refuse_existing_data(request : HostTypes::RestoreRequest) : Nil
        request.data_disks.each do |data|
          path = Paths.data_disk(request.target_vm_name, data.name)
          raise Error.new("#{path} is already there") if File.exists?(path)
        end
      end

      private def self.fetch_data_disks(client : S3::Client | S3::UrlReader, request : HostTypes::RestoreRequest, identity : String, reporter : Jobs::Reporter) : Nil
        request.data_disks.each do |data|
          path = Paths.data_disk(request.target_vm_name, data.name)
          restoring = fetch_data_disk(client, request, identity, data, path, reporter)
          reporter.check_cancelled!
          File.rename(restoring, path)
        end
      end

      private def self.restored_data_disks(request : HostTypes::RestoreRequest, source_xml : String) : Array(DomainXml::DataDisk)
        targets = begin
          DomainXml.data_disks(source_xml, DomainXml.primary_disk(source_xml)).to_h { |disk| {disk.name, disk.target} }
        rescue Error
          {} of String => String
        end
        letters = ("b".."z").map { |letter| "vd#{letter}" }
        used = Set(String).new
        request.data_disks.map do |data|
          target = targets[data.name]?
          target = nil if target && used.includes?(target)
          target ||= letters.find { |candidate| !used.includes?(candidate) && !targets.values.includes?(candidate) } || raise Error.new("there are too many extra disks to restore")
          used << target
          DomainXml::DataDisk.new(data.name, target, Paths.data_disk(request.target_vm_name, data.name))
        end
      end

      private def self.reset_identity(name : String, disk : String, network : HostTypes::NetworkSpec, kind : String = "netplan", reporter : Jobs::Reporter? = nil) : Nil
        args = [
          "--no-network", "-a", disk,
          "--delete", "/var/lib/tailscale/tailscaled.state",
          "--run-command", "rm -f /etc/ssh/ssh_host_*",
          "--truncate", "/etc/machine-id",
        ]
        config = File.join(Paths.scratch, "#{name}-netplan.yaml")
        target = case kind
                 when "networkmanager"
                   File.write(config, RestoreNetwork.keyfile(network), perm: 0o600)
                   GuestNet::Keyfile.main_path
                 when "none"
                   nil
                 else
                   File.write(config, Netplan.render(network), perm: 0o600)
                   "/etc/netplan/50-hotdish.yaml"
                 end
        if target
          args.concat(["--upload", "#{config}:#{target}", "--chmod", "0600:#{target}"])
        else
          reporter.try(&.log("Hot Dish doesn't know how this VM configures its network, so it didn't write the new address. Set it by hand from the Console once the restore finishes"))
        end
        begin
          Shell.run!("virt-customize", args, timeout: 10.minutes)
        ensure
          File.delete?(config)
        end
      end

      private def self.maybe_wait_for_agent(request : HostTypes::RestoreRequest, name : String, reporter : Jobs::Reporter) : Nil
        if request.wait_for_agent
          wait_for_agent(name, request.virt_type, reporter)
        else
          reporter.log("not waiting for the guest agent, #{request.source_vm_name} never had one that answered")
        end
      end

      private def self.define_and_start(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader, mac : String, interface : DomainXml::Interface, persistent : Bool, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        source = client.get(request.object_prefix + Naming::DOMAIN_OBJECT, 1_i64 * 1024 * 1024)
        Dir.mkdir_p(Paths.console_logs)
        options = DomainXml::Options.new(
          name: name,
          mac: mac,
          disk_path: Paths.disk(name),
          console_log: Paths.console_log(name),
          vcpus: request.vcpus,
          ram_mb: request.ram_mb,
          interface: interface,
          nvram_path: "/var/lib/libvirt/qemu/nvram/#{name}_VARS.fd",
          data_disks: restored_data_disks(request, source)
        )
        options = TrafficControl.fit(options, source, name) { |line| reporter.log(line) }
        path = File.join(Paths.scratch, "#{name}-domain.xml")
        File.write(path, DomainXml.rewrite(source, options), perm: 0o600)
        begin
          Virsh.define(path)
        ensure
          File.delete?(path)
        end
        Virsh.autostart(name) if persistent
        reporter.phase("starting vm")
        Virsh.start(name)
      end

      private def self.discard_domain(name : String, disk : String, request : HostTypes::RestoreRequest) : Nil
        Virsh.destroy(name)
        Virsh.undefine(name)
        File.delete?(disk)
        File.delete?(disk + RESTORING_SUFFIX)
        request.data_disks.each do |data|
          path = Paths.data_disk(name, data.name)
          File.delete?(path)
          File.delete?(path + RESTORING_SUFFIX)
        end
        File.delete?(Paths.console_log(name))
      rescue ex
        Log.warn { "couldn't remove everything left over from #{name}: #{ex.message}" }
      end

      private def self.ensure_drill_network(reporter : Jobs::Reporter) : Nil
        unless Virsh.network_exists?(DRILL_NETWORK)
          reporter.log("creating the isolated #{DRILL_NETWORK} network for drills")
          path = File.join(Paths.scratch, "#{DRILL_NETWORK}.xml")
          xml = XML.build(indent: "  ") do |builder|
            builder.element("network") do
              builder.element("name") { builder.text(DRILL_NETWORK) }
              builder.element("bridge", {"name" => DRILL_BRIDGE, "stp" => "on", "delay" => "0"})
            end
          end
          File.write(path, xml, perm: 0o600)
          begin
            Virsh.run!(["net-define", path])
          ensure
            File.delete?(path)
          end
        end
        Virsh.run!(["net-start", DRILL_NETWORK]) unless Virsh.network_active?(DRILL_NETWORK)
        Virsh.run(["net-autostart", DRILL_NETWORK])
      end

      private def self.stop_domain(name : String, reporter : Jobs::Reporter) : Nil
        return unless Virsh.live?(name)
        Virsh.shutdown(name)
        60.times do
          return if Virsh.shut_off?(name)
          sleep 2.seconds
        end
        reporter.log("VM ignored the shutdown request, powering it off")
        Virsh.destroy(name)
        10.times do
          return if Virsh.shut_off?(name)
          sleep 1.second
        end
        raise Error.new("#{name} wouldn't shut down or power off")
      end

      private def self.wait_for_agent(name : String, virt_type : String, reporter : Jobs::Reporter) : Nil
        timeout = Backups.ping_timeout(virt_type)
        reporter.phase("waiting for guest agent")
        deadline = Time.instant + timeout
        while Time.instant < deadline
          reporter.check_cancelled!
          state = Virsh.state(name)
          if state.nil? || state.in?("shut off", "crashed")
            raise Error.new("#{name} stopped while Hot Dish was waiting for the guest agent (#{state || "gone"})")
          end
          if Virsh.agent_ping(name)
            reporter.log("guest agent answered")
            return
          end
          sleep Tools.ping_interval
        end
        raise Error.new("the guest agent didn't answer within #{timeout.total_minutes.to_i} minutes")
      end
    end
  end
end
