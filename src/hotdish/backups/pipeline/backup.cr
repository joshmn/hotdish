module Hotdish
  module Backups
    module Pipeline
      class Backup
        SCRATCH_MODE = 0o711

        def initialize(@request : HostTypes::BackupRequest, @reporter : Jobs::Reporter)
        end

        def call : HostTypes::BackupResult
          started = Time.instant
          vm = @request.vm_name
          prefix = @request.object_prefix
          raise Error.new("#{prefix.inspect} isn't a valid backup prefix, not backing up") unless Naming.valid_prefix?(prefix)
          raise Error.new(RescueState.refusal(vm, "backing it up")) if RescueState.active?(vm)
          prepare_scratch
          clean_stale_scratch(vm)
          client = S3::Client.new(@request.s3)
          created_at = Time.utc
          scratch = Naming.scratch_file(vm, created_at)
          made = nil.as(String?)
          copied = false
          decided = false
          extra_scratch = {} of String => String
          begin
            @reporter.phase("preparing")
            live = Virsh.live?(vm)
            domain_xml = Virsh.dumpxml(vm)
            disk = DomainXml.primary_disk(domain_xml, Paths.disk(vm))
            data_disks = DomainXml.data_disks(domain_xml, disk)
            data_disks.each { |data| extra_scratch[data.target] = Naming.data_disk_scratch(vm, created_at, data.name) }
            unless data_disks.empty?
              @reporter.log("also backing up #{data_disks.size} extra #{data_disks.size == 1 ? "disk" : "disks"}: #{data_disks.map(&.name).join(", ")}")
            end
            data_states = data_disks.map { |data| Checkpoints::DiskState.new(data.name, data.target, data.path, Virsh.capacity(vm, data.target)) }
            capacity = Virsh.capacity(vm, disk.target)
            virtual = capacity + data_states.sum(0_i64, &.virtual_size)
            copies = {disk.target => scratch}.merge(extra_scratch)
            @reporter.check_cancelled!
            decision = Checkpoints.decide(@request, live, domain_xml, disk, capacity, client, @reporter, data_states)
            parent = decision.parent
            made = decision.checkpoint if live
            stream = StreamedCopy.new
            copy = HostCopy.new
            streaming = @request.stream && live
            @reporter.log("the VM is off, so this backup is copied on the host before it's uploaded") if @request.stream && !live
            stream.claim_stream(vm, virtual, copies.values, @reporter) if streaming
            copy.claim_copy(vm, domain_xml, virtual, parent, copies, @reporter) unless streaming
            decided = true
            if live
              loop do
                begin
                  if streaming
                    socket = DiskExport.prepare(vm)
                    stream.begin_stream(vm, domain_xml, disk, copies, socket, @reporter, parent.try(&.checkpoint), made)
                  else
                    copy.copy_live(vm, domain_xml, disk, scratch, @reporter, extra_scratch, parent.try(&.checkpoint), made)
                  end
                  break
                rescue ex : Virsh::BeginFailed
                  copies.each_value { |path| File.delete?(path) }
                  if streaming
                    @reporter.log("libvirt couldn't start a streamed backup (#{ex.message}), copying on the host first instead")
                    streaming = false
                    DiskExport.remove(vm)
                    copy.claim_copy(vm, domain_xml, virtual, parent, copies, @reporter)
                    next
                  end
                  Checkpoints.drop_all(vm, @reporter)
                  if parent
                    @reporter.log("libvirt couldn't start a changes-only backup (#{ex.message}), taking a full backup instead")
                    parent = nil
                    copy.claim_copy(vm, domain_xml, virtual, nil, copies, @reporter)
                  elsif made
                    @reporter.log("libvirt couldn't start a backup with a checkpoint (#{ex.message}), taking a full backup with no checkpoint")
                    made = nil
                  else
                    raise ex
                  end
                end
              end
            else
              reclaim_disks(vm)
              copy.copy_offline(disk, scratch, @reporter)
              data_disks.each do |data|
                copy.copy_offline(DomainXml::Disk.new("disk", data.target, data.path), extra_scratch[data.target], @reporter)
              end
            end
            @reporter.check_cancelled!
            if streaming
              copied = true
              begin
                sent, entries = stream.send(client, @request, disk, data_disks, parent, @reporter)
              rescue ex
                copied = false
                raise ex
              ensure
                Virsh.job_abort(vm)
                DiskExport.remove(vm)
              end
              uploaded = sent.upload
              virtual_size = sent.virtual_size
              source_bytes = sent.source_bytes
            else
              if parent
                QemuImg.detach(scratch)
                extra_scratch.each_value { |path| QemuImg.detach(path) }
              end
              image = QemuImg.info(scratch)
              virtual_size = image.virtual_size
              Pipeline::CopyJob.new.check_same_size!(virtual_size, parent.try(&.virtual_size))
              copied = true
              source_bytes = File.size(scratch).to_i64
              if parent
                @reporter.log("copied #{Backups.human_bytes(source_bytes)} of changes from a #{Backups.human_bytes(virtual_size)} disk")
              else
                @reporter.log("copied #{Backups.human_bytes(source_bytes)} from a #{Backups.human_bytes(virtual_size)} disk")
              end
              @reporter.phase("compress, encrypt and upload")
              uploaded = Transfer.upload_file(client, scratch, prefix + Naming::DISK_OBJECT, @request.age_recipient, @reporter).upload
              @reporter.check_cancelled!
              entries = data_disks.map do |data|
                copy.upload_data_disk(client, prefix, data, extra_scratch[data.target], @request.age_recipient, @reporter, parent.try { |found| found.pieces.last?.try(&.disk(data.name)) }, !parent.nil?)
              end
            end
            client.put(prefix + Naming::DOMAIN_OBJECT, domain_xml)
            verify(client, prefix, uploaded, entries)
            manifest = Manifest.build(@request, uploaded, virtual_size, source_bytes, created_at, Pipeline::ManifestExtra.new.inferred_extra(domain_xml, virtual_size), made, parent, entries)
            text = manifest.to_text
            client.put(prefix + Naming::MANIFEST_OBJECT, text)
            @reporter.log("backup uploaded to #{prefix}")
            if checkpoint = made
              Checkpoints.settle(vm, checkpoint, prefix, disk.source || Paths.disk(vm), manifest.piece(prefix), parent, created_at, @reporter, data_states)
            end
            HostTypes::BackupResult.new(prefix, uploaded.bytes, uploaded.sha256, (Time.instant - started).total_milliseconds.to_i64, text)
          rescue ex
            discard_remote(client, prefix, @reporter)
            forget_checkpoint(vm, decided, made, copied, @reporter)
            raise ex
          ensure
            File.delete?(scratch)
            extra_scratch.each_value { |path| File.delete?(path) }
            ScratchSpace.release(vm)
          end
        end

        private def verify(client : S3::Client, prefix : String, uploaded : S3::Upload, entries : Array(Manifest::DiskEntry)) : Nil
          @reporter.phase("checking uploaded size")
          remote_size = client.head(prefix + Naming::DISK_OBJECT)
          unless remote_size == uploaded.bytes
            raise Error.new("uploaded #{uploaded.bytes} bytes but the bucket lists #{remote_size.inspect}")
          end
          entries.each do |entry|
            reported = client.head(prefix + entry.object)
            raise Error.new("uploaded #{entry.size_bytes} bytes of #{entry.name} but the bucket lists #{reported.inspect}") unless reported == entry.size_bytes
          end
          @reporter.log("the bucket lists #{remote_size} bytes, which matches what was uploaded")
        end

        private def reclaim_disks(vm : String) : Nil
          DiskOwner.reclaim(vm)
        rescue error : DiskOwner::Error
          raise Error.new(error.message)
        end

        private def forget_checkpoint(vm : String, decided : Bool, made : String?, copied : Bool, reporter : Jobs::Reporter) : Nil
          return unless decided
          if copied
            made.try { |name| Virsh.checkpoint_delete(vm, name) }
          else
            Checkpoints.drop_all(vm, reporter)
          end
        rescue ex
          reporter.log("couldn't clean up the checkpoints of #{vm}: #{ex.message}")
        end

        private def clean_stale_scratch(vm : String) : Nil
          pattern = /\A#{Regex.escape(vm)}-(\d{8}T\d{6}Z(-[a-z][a-z0-9]{0,11})?\.qcow2|backup\.xml|checkpoint\.xml)\z/
          Dir.each_child(Paths.scratch) do |entry|
            File.delete?(File.join(Paths.scratch, entry)) if entry.matches?(pattern)
          end
        end

        private def discard_remote(client : S3::Client, prefix : String, reporter : Jobs::Reporter) : Nil
          client.delete_prefix(prefix)
        rescue ex
          reporter.log("couldn't delete the partial upload under #{prefix}: #{ex.message}")
        end

        private def prepare_scratch : Nil
          Dir.mkdir_p(Paths.scratch)
          File.chmod(Paths.scratch, SCRATCH_MODE) unless File.info(Paths.scratch).permissions.value == SCRATCH_MODE
        end
      end
    end
  end
end
