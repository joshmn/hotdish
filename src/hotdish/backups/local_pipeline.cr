require "../files"
require "./backups"
require "./naming"
require "./manifest"
require "./job_info"
require "./domain_xml"
require "./backup_xml"
require "./virsh"
require "./streams"
require "./transfer"
require "./host_tools"

module Hotdish
  module Backups
    module LocalPipeline
      RESTORING_SUFFIX = ".restoring"
      PREVIOUS_SUFFIX  = ".pre-restore"
      DRILL_NETWORK    = "hotdish-drill"
      DRILL_BRIDGE     = "hdrill0"

      def self.backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
        started = Time.monotonic
        vm = request.vm_name
        prefix = request.object_prefix
        raise Error.new("#{prefix.inspect} isn't a valid backup prefix, not backing up") unless Naming.valid_prefix?(prefix)
        Dir.mkdir_p(Paths.scratch)
        clean_stale_scratch(vm)
        client = S3::Client.new(request.s3)
        created_at = Time.utc
        scratch = Naming.scratch_file(vm, created_at)
        begin
          reporter.phase("preparing")
          live = Virsh.live?(vm)
          domain_xml = Virsh.dumpxml(vm)
          disk = DomainXml.primary_disk(domain_xml, Paths.disk(vm))
          ensure_scratch_space(vm, disk, reporter)
          reporter.check_cancelled!
          if live
            copy_live(vm, domain_xml, disk, scratch, reporter)
          else
            copy_offline(disk, scratch, reporter)
          end
          reporter.check_cancelled!
          image = QemuImg.info(scratch)
          source_bytes = File.size(scratch)
          reporter.log("copied #{Backups.human_bytes(source_bytes)} from a #{Backups.human_bytes(image.virtual_size)} disk")
          reporter.phase("compress, encrypt and upload")
          uploaded = Transfer.upload_file(client, scratch, prefix + Naming::DISK_OBJECT, request.age_recipient, reporter)
          reporter.check_cancelled!
          client.put(prefix + Naming::DOMAIN_OBJECT, domain_xml)
          reporter.phase("verify")
          remote_size = client.head(prefix + Naming::DISK_OBJECT)
          unless remote_size == uploaded.upload.bytes
            raise Error.new("uploaded #{uploaded.upload.bytes} bytes but the bucket lists #{remote_size.inspect}")
          end
          manifest = Manifest.build(request, uploaded.upload, image.virtual_size, source_bytes, created_at)
          text = manifest.to_text
          client.put(prefix + Naming::MANIFEST_OBJECT, text)
          reporter.log("backup uploaded to #{prefix}")
          HostTypes::BackupResult.new(prefix, uploaded.upload.bytes, uploaded.upload.sha256, (Time.monotonic - started).total_milliseconds.to_i64, text)
        rescue ex
          discard_remote(client, prefix, reporter)
          raise ex
        ensure
          Hotdish.delete_file?(scratch)
        end
      end

      def self.restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
        Dir.mkdir_p(Paths.scratch)
        client = S3::Client.new(request.s3)
        reporter.phase("reading manifest")
        manifest = fetch_manifest(client, request.object_prefix)
        identity = write_identity(request.age_identity)
        begin
          case request.mode
          in .in_place? then restore_in_place(request, client, manifest, identity, reporter)
          in .as_new?   then restore_as_new(request, client, manifest, identity, reporter)
          in .drill?    then restore_drill(request, client, manifest, identity, reporter)
          end
        ensure
          Hotdish.delete_file?(identity)
        end
      end

      private def self.copy_live(vm : String, domain_xml : String, disk : DomainXml::Disk, scratch : String, reporter : Jobs::Reporter) : Nil
        xml_path = File.join(Paths.scratch, "#{vm}-backup.xml")
        File.write(xml_path, BackupXml.build(DomainXml.disks(domain_xml), disk, scratch), perm: 0o600)
        reporter.phase("freeze")
        frozen = false
        begun = false
        begin
          frozen = Virsh.freeze(vm, reporter)
          Virsh.backup_begin(vm, xml_path)
          begun = true
        ensure
          Virsh.thaw(vm, reporter) if frozen
          Hotdish.delete_file?(xml_path)
        end
        reporter.phase("copy")
        finished = false
        begin
          wait_for_copy(vm, scratch, reporter)
          finished = true
        ensure
          Virsh.job_abort(vm) if begun && !finished
        end
      end

      private def self.wait_for_copy(vm : String, scratch : String, reporter : Jobs::Reporter) : Nil
        lost = 0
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
              reporter.progress("copy", info.percent, info.processed, info.total)
            else
              outcome = Virsh.job_info(vm, completed: true)
              raise Error.new("libvirt reported that the backup job failed") if outcome.try(&.failed?)
              raise Error.new("libvirt cancelled the backup job") if outcome.try(&.cancelled?)
              break
            end
          end
          sleep Tools.poll_interval
        end
        raise Error.new("the libvirt backup job finished but didn't leave a file") unless File.exists?(scratch)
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
        child = Child.new("qemu-img", Tools.qemu_img, ["convert", "-f", "qcow2", "-O", "qcow2", source, scratch], Process::Redirect::Close, Process::Redirect::Close)
        begin
          until child.exited?
            if reporter.cancelled?
              child.terminate
              child.wait
              reporter.check_cancelled!
            end
            reporter.progress("copy", bytes_done: (File.exists?(scratch) ? File.size(scratch) : 0_i64), bytes_total: total)
            sleep Tools.poll_interval
          end
          failure = child.failure
          raise failure if failure
        ensure
          child.terminate
          child.close
        end
      end

      private def self.ensure_scratch_space(vm : String, disk : DomainXml::Disk, reporter : Jobs::Reporter) : Nil
        capacity = Virsh.capacity(vm, disk.target)
        free = Disk.free_bytes(Paths.scratch)
        if free < capacity
          raise CapacityError.new("scratch space has #{Backups.human_bytes(free)} free but #{vm}'s disk is #{Backups.human_bytes(capacity)}")
        end
        reporter.log("scratch space has #{Backups.human_bytes(free)} free, the disks need #{Backups.human_bytes(capacity)}")
      end

      private def self.clean_stale_scratch(vm : String) : Nil
        pattern = /\A#{Regex.escape(vm)}-(\d{8}T\d{6}Z\.qcow2|backup\.xml)\z/
        Dir.each_child(Paths.scratch) do |entry|
          Hotdish.delete_file?(File.join(Paths.scratch, entry)) if entry.matches?(pattern)
        end
      end

      private def self.discard_remote(client : S3::Client, prefix : String, reporter : Jobs::Reporter) : Nil
        client.delete_prefix(prefix)
      rescue ex
        reporter.log("couldn't delete the partial upload under #{prefix}: #{ex.message}")
      end

      private def self.fetch_manifest(client : S3::Client, prefix : String) : Manifest
        key = prefix + Naming::MANIFEST_OBJECT
        client.head(key) || raise NotFound.new("#{prefix} has no manifest, so the backup never finished")
        Manifest.parse(client.get(key))
      end

      private def self.write_identity(identity : String) : String
        path = File.join(Paths.scratch, "identity-#{Random::Secure.hex(8)}")
        File.write(path, identity.ends_with?("\n") ? identity : identity + "\n", perm: 0o600)
        path
      end

      private def self.fetch_disk(client : S3::Client, request : HostTypes::RestoreRequest, manifest : Manifest, identity : String, destination : String, reporter : Jobs::Reporter) : String
        directory = File.dirname(destination)
        Dir.mkdir_p(directory)
        needed = (manifest.source_disk_bytes * 1.1).to_i64
        free = Disk.free_bytes(directory)
        if free < needed
          raise CapacityError.new("#{directory} has #{Backups.human_bytes(free)} free but the restored disk needs #{Backups.human_bytes(needed)}")
        end
        restoring = destination + RESTORING_SUFFIX
        Hotdish.delete_file?(restoring)
        begin
          reporter.phase("download, decrypt and decompress")
          result = Transfer.download_file(client, request.object_prefix + Naming::DISK_OBJECT, restoring, identity, reporter)
          unless result.sha256 == manifest.sha256
            raise Error.new("checksum mismatch, downloaded #{result.sha256} but the manifest says #{manifest.sha256}")
          end
          unless result.bytes == manifest.size_bytes
            raise Error.new("downloaded #{result.bytes} bytes but the manifest says #{manifest.size_bytes}")
          end
          reporter.log("checksum matches the manifest")
          reporter.phase("verify")
          QemuImg.verify_qcow2(restoring, manifest.source_disk_virtual_size)
          restoring
        rescue ex
          Hotdish.delete_file?(restoring)
          raise ex
        end
      end

      private def self.restore_in_place(request : HostTypes::RestoreRequest, client : S3::Client, manifest : Manifest, identity : String, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        disk = DomainXml.primary_disk(Virsh.dumpxml(name), Paths.disk(name))
        path = disk.source || raise Error.new("#{name} has no disk file to restore over")
        restoring = fetch_disk(client, request, manifest, identity, path, reporter)
        previous = path + PREVIOUS_SUFFIX
        begin
          reporter.check_cancelled!
          reporter.phase("stopping vm")
          stop_domain(name, reporter)
          Hotdish.delete_file?(previous)
          File.rename(path, previous)
          File.rename(restoring, path)
        rescue ex
          Hotdish.delete_file?(restoring)
          raise ex
        end
        reporter.phase("starting vm")
        begin
          Virsh.start(name)
        rescue ex
          reporter.log("vm wouldn't start on the restored disk, putting the old disk back")
          File.rename(previous, path)
          Virsh.run(["start", name])
          raise ex
        end
        wait_for_agent(name, request.virt_type, reporter)
        Hotdish.delete_file?(previous)
        reporter.log("restored #{name} in place, the old disk is deleted")
      end

      private def self.restore_as_new(request : HostTypes::RestoreRequest, client : S3::Client, manifest : Manifest, identity : String, reporter : Jobs::Reporter) : Nil
        network = request.network || raise Error.new("restoring as a new VM needs a network")
        name = request.target_vm_name
        disk = Paths.disk(name)
        refuse_existing(name, disk)
        begin
          restoring = fetch_disk(client, request, manifest, identity, disk, reporter)
          reporter.check_cancelled!
          File.rename(restoring, disk)
          reporter.phase("resetting identity")
          reset_identity(name, disk, network)
          reporter.phase("defining vm")
          interface = DomainXml::Interface.new("bridge", network.bridge, network.address)
          define_and_start(request, client, network.mac, interface, true, reporter)
          wait_for_agent(name, request.virt_type, reporter)
          reporter.log("restored #{request.source_vm_name} as the new VM #{name}")
        rescue ex
          reporter.log("the restore failed, removing #{name}")
          discard_domain(name, disk)
          raise ex
        end
      end

      private def self.restore_drill(request : HostTypes::RestoreRequest, client : S3::Client, manifest : Manifest, identity : String, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        disk = Paths.disk(name)
        refuse_existing(name, disk)
        begin
          ensure_drill_network(reporter)
          restoring = fetch_disk(client, request, manifest, identity, disk, reporter)
          reporter.check_cancelled!
          File.rename(restoring, disk)
          reporter.phase("defining drill vm")
          interface = DomainXml::Interface.new("network", DRILL_NETWORK)
          define_and_start(request, client, Mac.random, interface, false, reporter)
          wait_for_agent(name, request.virt_type, reporter)
          reporter.log("drill VM #{name} booted and the guest agent answered")
        ensure
          reporter.log("removing drill VM #{name}")
          discard_domain(name, disk)
        end
      end

      private def self.refuse_existing(name : String, disk : String) : Nil
        raise Error.new("libvirt already has a domain named #{name}") if Virsh.exists?(name)
        raise Error.new("#{disk} is already there") if File.exists?(disk)
      end

      private def self.reset_identity(name : String, disk : String, network : HostTypes::NetworkSpec) : Nil
        netplan = File.join(Paths.scratch, "#{name}-netplan.yaml")
        File.write(netplan, Netplan.render(network), perm: 0o600)
        begin
          Shell.run!("sudo", ["-n", Paths.helper, "reset-identity", disk, netplan])
        ensure
          Hotdish.delete_file?(netplan)
        end
      end

      private def self.define_and_start(request : HostTypes::RestoreRequest, client : S3::Client, mac : String, interface : DomainXml::Interface, persistent : Bool, reporter : Jobs::Reporter) : Nil
        name = request.target_vm_name
        source = client.get(request.object_prefix + Naming::DOMAIN_OBJECT)
        Dir.mkdir_p(Paths.console_logs)
        options = DomainXml::Options.new(
          name: name,
          mac: mac,
          disk_path: Paths.disk(name),
          console_log: Paths.console_log(name),
          vcpus: request.vcpus,
          ram_mb: request.ram_mb,
          interface: interface,
          nvram_path: "/var/lib/libvirt/qemu/nvram/#{name}_VARS.fd"
        )
        path = File.join(Paths.scratch, "#{name}-domain.xml")
        File.write(path, DomainXml.rewrite(source, options), perm: 0o600)
        begin
          Virsh.define(path)
        ensure
          Hotdish.delete_file?(path)
        end
        Virsh.autostart(name) if persistent
        reporter.phase("starting vm")
        Virsh.start(name)
      end

      private def self.discard_domain(name : String, disk : String) : Nil
        Virsh.destroy(name)
        Virsh.undefine(name)
        Hotdish.delete_file?(disk)
        Hotdish.delete_file?(disk + RESTORING_SUFFIX)
        Hotdish.delete_file?(Paths.console_log(name))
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
            Hotdish.delete_file?(path)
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
        deadline = Time.monotonic + timeout
        while Time.monotonic < deadline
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
