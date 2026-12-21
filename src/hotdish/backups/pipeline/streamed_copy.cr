module Hotdish
  module Backups
    module Pipeline
      class StreamedCopy
        record Streamed, upload : S3::Upload, virtual_size : Int64, source_bytes : Int64

        @export : DiskExport?

        def begin_stream(vm : String, domain_xml : String, disk : DomainXml::Disk, copies : Hash(String, String), reporter : Jobs::Reporter, incremental : String?, checkpoint : String?) : Nil
          export = @export = DiskExport.new(domain_xml)
          export.prepare
          Pipeline::CopyJob.new.begin_job(vm, BackupXml.pull(DomainXml.disks(domain_xml), copies, export.socket, incremental), domain_xml, disk, copies.keys, checkpoint, reporter)
        end

        def close : Nil
          @export.try(&.remove)
          @export = nil
        end

        def send(client : S3::Client | Mirrors, request : HostTypes::BackupRequest, disk : DomainXml::Disk, data_disks : Array(DomainXml::DataDisk), parent : HostTypes::ChainParent?, reporter : Jobs::Reporter) : {Streamed, Array(Manifest::DiskEntry)}
          vm = request.vm_name
          prefix = request.object_prefix
          sent = stream_disk(client, vm, disk.target, prefix + Naming::DISK_OBJECT, request.age_recipient, reporter, parent.try(&.virtual_size), !parent.nil?)
          entries = data_disks.map do |data|
            before = parent.try { |found| earlier_disk(found, data) }
            object = Naming.data_disk_object(data.name)
            part = stream_disk(client, vm, data.target, prefix + object, request.age_recipient, reporter, before.try(&.virtual_size), !parent.nil?)
            Manifest::DiskEntry.new(data.name, data.target, object, part.upload.bytes, part.upload.sha256, part.virtual_size, part.source_bytes)
          end
          finish_stream(vm)
          {sent, entries}
        end

        private def earlier_disk(parent : HostTypes::ChainParent, data : DomainXml::DataDisk) : HostTypes::ChainDisk
          parent.pieces.last?.try(&.disk(data.name)) || raise Error.new("the backup this one builds on has no copy of the disk #{data.name}, this backup couldn't be restored so it wasn't kept")
        end

        private def stream_disk(client : S3::Client | Mirrors, vm : String, target : String, key : String, recipient : String, reporter : Jobs::Reporter, earlier_size : Int64?, changes : Bool) : Streamed
          socket = @export.try(&.socket) || raise Error.new("no disk export socket for #{vm}")
          reporter.phase("reading the block list of #{target}")
          extents = DiskExport.extents(socket, target, changes)
          guard = -> do
            if ScratchSpace.low?
              Virsh.job_abort(vm)
              raise CapacityError.new("stopped the backup of #{vm} because the host is down to its last #{Backups.human_bytes(ScratchSpace::FLOOR)} of free space")
            end
          end
          NbdClient.open(socket, target) do |export|
            Pipeline::CopyJob.new.check_same_size!(export.size, earlier_size)
            source = Qcow2Stream.new(export.size, extents, changes)
            reporter.log("streaming #{Backups.human_bytes(source.size)}#{changes ? " of changes" : ""} from the #{Backups.human_bytes(export.size)} disk #{target} directly to storage")
            reporter.phase("compress, encrypt and upload")
            reader = ->(offset : Int64, into : Bytes) { export.read(offset, into) }
            uploaded = Transfer.upload_stream(client, source, reader, key, recipient, reporter, guard: guard)
            reporter.check_cancelled!
            Streamed.new(uploaded.upload, export.size, source.size)
          end
        end

        private def finish_stream(vm : String) : Nil
          info = Virsh.job_info(vm)
          raise Error.new("libvirt ended the backup job on #{vm} before the upload finished") unless info && info.active?
        end

        def claim_stream(vm : String, virtual : Int64, files : Array(String), reporter : Jobs::Reporter) : Nil
          needed = {virtual, ScratchSpace::STREAM_HEADROOM}.min
          ScratchSpace.claim(vm, needed, files) do |usable|
            "the host needs #{Backups.human_bytes(needed)} free to stream the disks of #{vm}, and only #{Backups.human_bytes(usable)} is free after the #{Backups.human_bytes(ScratchSpace::FLOOR)} Hot Dish leaves alone"
          end
        end
      end
    end
  end
end
