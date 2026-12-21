module Hotdish
  class FakeHost < Host
    class BackupPipeline
      def initialize(@fake : State, @host : FakeHost)
      end

      def backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
        domain = @fake.fetch(request.vm_name)
        raise Error.new(RescueState.refusal(request.vm_name, "backing it up")) if @host.rescue?(request.vm_name)
        started = Time.instant
        total = domain.disk_gb * 1024_i64 * 1024 * 1024 // 12
        reporter.phase("preparing")
        nap(0.4)
        reporter.check_cancelled!
        reporter.phase("compressing")
        steps = 5
        steps.times do |index|
          nap(0.3)
          reporter.progress("compressing", bytes_done: total * (index + 1) // steps, bytes_total: total, rate: 180_000_000_i64)
          reporter.check_cancelled!
        end
        reporter.phase("encrypting")
        nap(0.3)
        reporter.phase("uploading")
        steps.times do |index|
          nap(0.3)
          reporter.progress("uploading", bytes_done: total * (index + 1) // steps, bytes_total: total, rate: 60_000_000_i64)
          reporter.check_cancelled!
        end
        sha = Digest::SHA256.hexdigest("#{request.object_prefix}:#{total}")
        virtual = domain.disk_gb * 1024_i64 * 1024 * 1024
        checkpoint = nil.as(String?)
        parent = nil.as(HostTypes::ChainParent?)
        plan = request.chain
        entries = @host.data_disks(request.vm_name).map do |disk_name, disk|
          size = disk.size_gb * 1024_i64 * 1024 * 1024
          Backups::Manifest::DiskEntry.new(disk_name, disk.target, "disk-#{disk_name}.qcow2.zst.age", size // 12, Digest::SHA256.hexdigest("#{request.object_prefix}:#{disk_name}"), size, size // 4)
        end
        if plan && plan.checkpoints && domain.up? && domain.snapshots.empty?
          checkpoint = Backups::Naming.checkpoint_name(request.object_prefix)
          if wanted = plan.parent
            held = @fake.mutex.synchronize { @fake.checkpoints[request.vm_name]? }
            sizes = entries.map { |entry| {entry.name, entry.virtual_size} }.sort
            earlier = wanted.pieces.last?.try(&.disks.map { |item| {item.name, item.virtual_size} }.sort)
            if held && held.checkpoint == wanted.checkpoint && held.object_prefix == wanted.object_prefix && wanted.virtual_size == virtual && earlier == sizes
              parent = wanted
              total = {total // 10, 1_i64}.max
              sha = Digest::SHA256.hexdigest("#{request.object_prefix}:#{total}")
              entries = entries.map { |entry| entry.copy_with(size_bytes: {entry.size_bytes // 10, 1_i64}.max) }
              reporter.log("taking a changes-only backup, just what changed since #{wanted.object_prefix}")
            else
              reporter.log("the last checkpoint doesn't match, taking a full backup instead")
            end
          end
        end
        extra = {"vcpus" => domain.vcpus.to_s, "ram_mb" => domain.ram_mb.to_s, "disk_gb" => domain.disk_gb.to_s}
        built = Backups::Manifest.build(request, S3::Upload.new(total, sha, 1), virtual, total, Time.utc, extra, checkpoint, parent, entries)
        manifest = built.to_text
        if made = checkpoint
          pieces = (parent.try(&.pieces) || [] of HostTypes::ChainPiece) + [built.piece(request.object_prefix)]
          full_at = parent.try(&.full_at) || Time.utc.to_unix
          @fake.mutex.synchronize { @fake.checkpoints[request.vm_name] = HostTypes::ChainParent.new(request.object_prefix, made, virtual, full_at, pieces) }
        else
          @host.forget_checkpoint(request.vm_name)
        end
        reporter.log("backup uploaded to #{request.object_prefix}")
        HostTypes::BackupResult.new(request.object_prefix, total, sha, (Time.instant - started).total_milliseconds.to_i64, manifest, request.targets.map { |target| HostTypes::BackupCopy.new(target.id, true) })
      end

      def restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
        reporter.phase("downloading")
        nap(0.6)
        reporter.check_cancelled!
        reporter.phase("decrypting")
        nap(0.3)
        reporter.phase("unpacking disk")
        nap(0.6)
        reporter.check_cancelled!
        if request.incremental?
          reporter.log("this backup builds on #{request.chain.size} earlier backups, restoring all #{request.chain.size + 1} in order, oldest first")
          request.chain.each_with_index do |piece, index|
            reporter.phase("applying changes (#{index + 2} of #{request.chain.size + 1})")
            raise Error.new("the backups in this chain have different disk sizes, so it can't be restored") unless piece.virtual_size == request.expected_virtual_size
            nap(0.1)
          end
        end
        case request.mode
        in .in_place?
          domain = @fake.fetch(request.target_vm_name)
          @host.forget_checkpoint(request.target_vm_name)
          @host.delete_all_snapshots(request.target_vm_name, reporter)
          domain.state = HostTypes::DomainState::ShutOff
          reporter.phase("starting #{request.target_vm_name}")
          nap(0.3)
          domain.state = HostTypes::DomainState::Running
        in .as_new?, .drill?
          raise Error.new("#{@host.name} already has a VM named #{request.target_vm_name}") if @fake.mutex.synchronize { @fake.domains.has_key?(request.target_vm_name) }
          source_disk = @fake.mutex.synchronize { @fake.domains[request.source_vm_name]?.try(&.disk_gb) } || 20_i64
          network = request.network
          mac = network.try(&.mac) || @fake.random_mac
          address = network.try(&.address) || "10.77.0.#{@fake.random.rand(100..199)}"
          reporter.phase("creating the VM")
          nap(0.3)
          domain = FakeDomain.new(request.target_vm_name, @fake.new_uuid, HostTypes::DomainState::Running, request.vcpus, request.ram_mb, source_disk, mac.downcase, address)
          domain.console << @fake.boot_banner(request.target_vm_name)
          source_disks = @host.data_disks(request.source_vm_name)
          @fake.mutex.synchronize do
            @fake.domains[request.target_vm_name] = domain
            unless request.data_disks.empty?
              restored = {} of String => FakeDataDisk
              request.data_disks.each_with_index do |data, index|
                target = source_disks[data.name]?.try(&.target) || "vd#{('b'.ord + index).chr}"
                restored[data.name] = FakeDataDisk.new(target, {(data.virtual_size + 1024_i64**3 - 1) // 1024_i64**3, 1_i64}.max, true)
              end
              @fake.data_disks[request.target_vm_name] = restored
            end
          end
        end
        reporter.log("restored #{request.target_vm_name}")
      end

      private def nap(seconds : Float64) : Nil
        scaled = seconds * @host.sleep_scale
        if scaled > 0
          sleep scaled.seconds
        else
          Fiber.yield
        end
      end
    end
  end
end
