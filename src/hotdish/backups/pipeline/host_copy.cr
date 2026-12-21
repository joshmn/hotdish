module Hotdish
  module Backups
    module Pipeline
      class HostCopy
        def copy_live(vm : String, domain_xml : String, disk : DomainXml::Disk, scratch : String, reporter : Jobs::Reporter, extra : Hash(String, String) = {} of String => String, incremental : String? = nil, checkpoint : String? = nil) : Nil
          Pipeline::CopyJob.new.begin_job(vm, BackupXml.build(DomainXml.disks(domain_xml), {disk.target => scratch}.merge(extra), incremental), domain_xml, disk, extra.keys, checkpoint, reporter)
          reporter.phase("copy")
          finished = false
          begin
            wait_for_copy(vm, scratch, reporter, !incremental.nil?)
            extra.each_value { |path| raise Error.new("the libvirt backup job finished but didn't leave a file for #{File.basename(path)}") unless File.exists?(path) }
            finished = true
          ensure
            Virsh.job_abort(vm) unless finished
          end
          take_copy(scratch)
          extra.each_value { |path| take_copy(path) }
        end

        private def take_copy(scratch : String) : Nil
          result = Shell.run("sudo", ["-n", Paths.helper, "own-backup-copy", scratch], timeout: Virsh::QUICK)
          return if result.success?
          detail = result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")) || "no output"
          raise Error.new("libvirt left the copy owned by root and the root helper couldn't give it to hotdish: #{detail}")
        end

        private def wait_for_copy(vm : String, scratch : String, reporter : Jobs::Reporter, incremental : Bool = false) : Nil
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
                stop_if_full!(vm)
              else
                confirm_completed(vm, incremental)
                break
              end
            end
            sleep Tools.poll_interval
          end
          raise Error.new("the libvirt backup job finished but didn't leave a file") unless File.exists?(scratch)
        end

        private def confirm_completed(vm : String, incremental : Bool = false) : Nil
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

        private def wait_for_job_end(vm : String) : Nil
          30.times do
            info = Virsh.job_info(vm)
            return if info.nil? || !info.active?
            sleep Tools.poll_interval
          end
        end

        def copy_offline(disk : DomainXml::Disk, scratch : String, reporter : Jobs::Reporter) : Nil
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
              stop_if_full!(File.basename(source))
              sleep Tools.poll_interval
            end
            failure = child.failure
            raise failure if failure
          ensure
            child.terminate
            child.close
          end
        end

        private def stop_if_full!(name : String) : Nil
          return unless ScratchSpace.low?
          raise CapacityError.new("stopped copying #{name} because the host is down to its last #{Backups.human_bytes(ScratchSpace::FLOOR)} of free space")
        end

        def claim_copy(vm : String, domain_xml : String, virtual : Int64, parent : HostTypes::ChainParent?, copies : Hash(String, String), reporter : Jobs::Reporter) : Nil
          changed = parent.try { |found| Virsh.checkpoint_size(vm, found.checkpoint) }
          needed = changed ? {virtual, ScratchSpace.padded(changed)}.min : ScratchSpace.full_copy(virtual, ScratchSpace.used_bytes(domain_xml, copies.keys))
          usable = ScratchSpace.claim(vm, needed, copies.values) do |free|
            "the host needs #{Backups.human_bytes(needed)} free to copy the disks of #{vm} before uploading them, and only #{Backups.human_bytes(free)} is free after the #{Backups.human_bytes(ScratchSpace::FLOOR)} Hot Dish leaves alone"
          end
          reporter.log("scratch space has #{Backups.human_bytes(usable)} to use, the copy needs up to #{Backups.human_bytes(needed)}")
        end

        def upload_data_disk(client : S3::Client | Mirrors, prefix : String, data : DomainXml::DataDisk, scratch : String, recipient : String, reporter : Jobs::Reporter, before : HostTypes::ChainDisk? = nil, changes : Bool = false) : Manifest::DiskEntry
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
      end
    end
  end
end
