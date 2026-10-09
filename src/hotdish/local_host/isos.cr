require "xml"
require "socket"
require "digest/sha256"
require "../isos/rules"
require "../host/iso_types"
require "./local_host"
require "./iso_install"

module Hotdish
  class LocalHost < Host
    ISO_HELPER_TIMEOUT = 30.minutes
    ISO_SPARE_BYTES    = 1024_i64 * 1024 * 1024

    property iso_url_check : Bool = true

    def iso_folder(folder : String) : HostTypes::IsoFolder
      checked = iso_rule { IsoRules.check_folder!(folder) }
      files = [] of HostTypes::IsoFile
      if real = existing_iso_folder(checked)
        Dir.each_child(real) do |child|
          next unless IsoRules::NAME_PATTERN.matches?(child)
          info = File.info?(File.join(real, child), follow_symlinks: false)
          next unless info && info.file?
          files << HostTypes::IsoFile.new(child, info.size.to_i64, info.modification_time.to_unix)
        end
      end
      total, free = disk_sizes(checked)
      HostTypes::IsoFolder.new(checked, files.sort_by(&.name), free, total)
    rescue error : File::Error
      raise Error.new("couldn't read the ISO folder #{folder}: #{error.message}")
    end

    private def existing_iso_folder(folder : String) : String?
      return nil unless File.exists?(folder) || File.symlink?(folder)
      iso_rule { IsoRules.real_folder!(folder) }
    end

    def prepare_iso_folder(folder : String) : String
      checked = iso_rule { IsoRules.check_folder!(folder) }
      iso_helper(["iso-folder", checked], "couldn't set up #{checked}")
      iso_rule { IsoRules.real_folder!(checked) }
    end

    def download_iso(request : HostTypes::IsoDownload, reporter : Jobs::Reporter) : HostTypes::IsoAdded
      folder = prepare_iso_folder(request.folder)
      name = iso_rule { IsoRules.check_name!(request.name) }
      raise Error.new("#{name} is already in #{folder}") if File.exists?(File.join(folder, name)) || File.symlink?(File.join(folder, name))
      check_iso_url!(request.url)
      staging = iso_staging
      partial = File.join(staging, "download-#{Random::Secure.hex(8)}.part")
      begin
        reporter.phase("checking the size of #{name}")
        announced = iso_announced_size(request.url)
        limit = iso_room(folder)
        if size = announced
          raise Error.new("#{name} is #{iso_size_text(size)} and this host only has #{iso_size_text(limit)} free for it") if size > limit
          raise Error.new("#{name} is bigger than the #{iso_size_text(IsoRules::MAX_BYTES)} Hot Dish allows for one ISO") if size > IsoRules::MAX_BYTES
        end
        reporter.phase("downloading #{name}")
        digests = image_fetcher.download(request.url, partial, reporter, sha512: !request.sha512.nil?, limit: Math.min(limit, IsoRules::MAX_BYTES), guard: iso_guard)
        reporter.check_cancelled!
        if expected = request.sha256
          raise Error.new("the sha256 of #{name} is #{digests["sha256"]}, not the #{expected} you gave, so it was thrown away") unless digests["sha256"] == expected.downcase
          reporter.log("sha256 matches #{expected.downcase}")
        end
        if expected = request.sha512
          raise Error.new("the sha512 of #{name} doesn't match the one you gave, so it was thrown away") unless digests["sha512"]? == expected.downcase
          reporter.log("sha512 matches")
        end
        reporter.phase("saving #{name} in #{folder}")
        size = place_iso(folder, partial, name)
        reporter.log("#{name} is in #{folder}, #{iso_size_text(size)}, sha256 #{digests["sha256"]}")
        HostTypes::IsoAdded.new(name, size, digests["sha256"])
      ensure
        File.delete?(partial)
      end
    end

    def start_iso_upload(upload : HostTypes::IsoUpload) : Int64
      folder = prepare_iso_folder(upload.folder)
      name = iso_rule { IsoRules.check_name!(upload.name) }
      id = iso_rule { IsoRules.check_upload_id!(upload.upload_id) }
      raise Error.new("an ISO can't be empty") if upload.size_bytes <= 0
      raise Error.new("#{name} is bigger than the #{iso_size_text(IsoRules::MAX_BYTES)} Hot Dish allows for one ISO") if upload.size_bytes > IsoRules::MAX_BYTES
      raise Error.new("#{name} is already in #{folder}") if File.exists?(File.join(folder, name)) || File.symlink?(File.join(folder, name))
      part = upload_part(id)
      current = File.exists?(part) ? File.size(part).to_i64 : 0_i64
      meta = upload_meta(id)
      if File.exists?(meta)
        saved = HostTypes::IsoUpload.from_json(File.read(meta))
        unless saved.name == name && saved.size_bytes == upload.size_bytes && saved.folder == folder
          raise Error.new("upload #{id} was started for a different file, start a new one")
        end
      else
        current = 0_i64
        File.delete?(part)
      end
      needed = upload.size_bytes - current
      room = iso_room(folder)
      raise Error.new("#{name} is #{iso_size_text(upload.size_bytes)} and this host only has #{iso_size_text(room)} free for it") if needed > room
      File.write(meta, upload.copy_with(folder: folder, name: name).to_json, perm: 0o600)
      File.open(part, "a", 0o600) { }
      current
    end

    def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      id = iso_rule { IsoRules.check_upload_id!(upload_id) }
      raise Error.new("a chunk can be at most #{IsoRules::CHUNK_BYTES} bytes") if data.size > IsoRules::CHUNK_BYTES
      meta = upload_meta(id)
      raise Error.new("upload #{id} isn't open on this host, start it again") unless File.exists?(meta)
      upload = HostTypes::IsoUpload.from_json(File.read(meta))
      part = upload_part(id)
      info = File.info?(part, follow_symlinks: false) || raise Error.new("upload #{id} lost its partial file, start it again")
      raise Error.new("the partial file for upload #{id} isn't a regular file") unless info.file?
      current = info.size.to_i64
      return current if offset + data.size <= current && offset < current
      raise Error.new("this host has #{current} bytes of the upload, so the next chunk has to start there, not at #{offset}") unless offset == current
      raise Error.new("that chunk goes past the #{upload.size_bytes} bytes the upload said it had") if current + data.size > upload.size_bytes
      File.open(part, "a") { |file| file.write(data) }
      current + data.size
    end

    def finish_iso_upload(upload : HostTypes::IsoUpload, sha256 : String?) : HostTypes::IsoAdded
      id = iso_rule { IsoRules.check_upload_id!(upload.upload_id) }
      meta = upload_meta(id)
      raise Error.new("upload #{id} isn't open on this host") unless File.exists?(meta)
      saved = HostTypes::IsoUpload.from_json(File.read(meta))
      part = upload_part(id)
      size = File.size(part).to_i64
      raise Error.new("this host only has #{size} of #{saved.size_bytes} bytes, so the upload isn't done") unless size == saved.size_bytes
      digest = Digest::SHA256.new
      File.open(part) do |file|
        buffer = Bytes.new(1024 * 1024)
        while (count = file.read(buffer)) > 0
          digest.update(buffer[0, count])
        end
      end
      actual = digest.hexfinal
      if expected = sha256.try(&.strip.downcase.presence)
        unless actual == expected
          abort_iso_upload(id)
          raise Error.new("the sha256 of the uploaded file is #{actual}, not #{expected}, so it was thrown away")
        end
      end
      placed = place_iso(saved.folder, part, saved.name)
      File.delete?(meta)
      HostTypes::IsoAdded.new(saved.name, placed, actual)
    end

    def abort_iso_upload(upload_id : String) : Nil
      id = iso_rule { IsoRules.check_upload_id!(upload_id) }
      File.delete?(upload_part(id))
      File.delete?(upload_meta(id))
    end

    def delete_iso(folder : String, name : String) : Nil
      checked = iso_rule { IsoRules.check_folder!(folder) }
      file = iso_rule { IsoRules.check_name!(name) }
      path = File.join(checked, file)
      if user = iso_user(path)
        raise Error.new("#{user} still has #{file} in its CD drive, eject it first")
      end
      iso_helper(["iso-remove", checked, file], "couldn't remove #{file}")
    end

    def provision_iso(spec : HostTypes::IsoInstallSpec, reporter : Jobs::Reporter) : String
      name = spec.name
      raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
      raise Error.new("firmware has to be uefi or bios") unless {"uefi", "bios"}.includes?(spec.firmware)
      iso = iso_rule { IsoRules.file!(spec.folder, spec.iso) }
      drivers = spec.drivers_iso.try { |file| iso_rule { IsoRules.file!(spec.folder, file) } }
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      disk = Paths.disk(name)
      raise Error.new("#{disk} already exists, so #{name} can't be created on #{@name}") if File.exists?(disk)
      if spec.tpm
        raise Error.new("#{@name} can't give VMs a TPM because swtpm isn't installed, run apt install swtpm swtpm-tools on #{@name}") unless Process.find_executable("swtpm")
      end
      virt_type = resolve_virt_type(spec.virt_type)
      osinfo = iso_osinfo(spec.osinfo, reporter)
      Dir.mkdir_p(Paths.disks)
      Dir.mkdir_p(Paths.console_logs)

      reporter.phase("creating an empty #{spec.disk_gb} GB disk")
      Shell.run!("qemu-img", ["create", "-q", "-f", "qcow2", disk, "#{spec.disk_gb}G"], timeout: 5.minutes)
      reporter.check_cancelled!

      reporter.phase("creating the VM on #{virt_type}")
      begin
        args = IsoInstall.args(spec.copy_with(osinfo: osinfo), arch, virt_type, disk, iso, drivers, Paths.console_log(name))
        result = Shell.run!("virt-install", args, timeout: 10.minutes)
        result.stdout.lines.map(&.strip).reject(&.empty?).each { |line| reporter.log(line) }
      rescue error : Exception
        File.delete?(disk) unless domain(name)
        raise error
      end

      begin
        if rules = spec.firewall_rules
          reporter.phase("applying the firewall")
          begin
            set_firewall(name, spec.network.mac, spec.network.addresses, rules)
          rescue error : Host::Error
            reporter.log("couldn't apply the firewall, so #{name} has the basic traffic filter for now: #{error.message}")
            set_ip_filter(name, spec.network.mac, spec.network.addresses)
          end
        else
          reporter.phase("locking the VM to its address")
          set_ip_filter(name, spec.network.mac, spec.network.addresses)
        end
      rescue error : Exception
        Virsh.run(["autostart", "--disable", name])
        raise error
      end
      Virsh.run!(["autostart", name])
      reporter.log("#{name} is booting from #{spec.iso}, open its Console to run the installer")
      Virsh.run!(["domuuid", name], timeout: Virsh::QUICK).stdout.strip
    end

    def eject_iso(name : String) : Array(String)
      raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      rewritten, ejected = IsoInstall.ejected(xml)
      if domain_up?(name)
        rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
        rows.select { |row| row.device == "cdrom" && row.source }.each do |row|
          result = Virsh.run(["change-media", name, row.target, "--eject", "--live", "--force"], timeout: Virsh::QUICK)
          Log.warn { "couldn't eject #{row.target} from running #{name}: #{result.stderr.strip}" } unless result.success?
        end
      end
      Virsh.run!(["define", "/dev/stdin"], input: rewritten, timeout: Virsh::QUICK)
      ejected
    end

    private def iso_osinfo(wanted : String, reporter : Jobs::Reporter) : String
      raise Error.new("#{wanted} isn't a valid osinfo name") unless wanted.matches?(/\A[a-z0-9][a-z0-9.+-]{0,40}\z/)
      known = known_osinfo
      return wanted if known.empty? || known.includes?(wanted)
      fallback = IsoInstall.fallback_osinfo(wanted, known)
      reporter.log("this host's libvirt doesn't know #{wanted}, using #{fallback} instead")
      fallback
    end

    private def iso_rule(& : -> T) : T forall T
      yield
    rescue error : IsoRules::Refused
      raise Error.new(error.message || "that ISO path was refused")
    end

    private def iso_helper(args : Array(String), failure : String) : String
      command, full = privileged(args)
      result = Shell.run(command, full, timeout: ISO_HELPER_TIMEOUT)
      unless result.success?
        reason = result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence
        raise Error.new(reason ? "#{failure}: #{reason}" : failure)
      end
      result.stdout.strip.lines.last?.try(&.strip) || ""
    end

    private def place_iso(folder : String, staged : String, name : String) : Int64
      output = iso_helper(["iso-place", folder, staged, name], "couldn't save #{name} in #{folder}")
      output.to_i64? || File.size(File.join(folder, name)).to_i64
    end

    private def iso_staging : String
      dir = File.join(Paths.scratch, "isos")
      Dir.mkdir_p(dir, 0o750)
      dir
    end

    private def upload_part(id : String) : String
      File.join(iso_staging, "upload-#{id}.part")
    end

    private def upload_meta(id : String) : String
      File.join(iso_staging, "upload-#{id}.json")
    end

    private def iso_room(folder : String) : Int64
      _, folder_free = disk_sizes(folder)
      _, staging_free = disk_sizes(iso_staging)
      same = device_of(folder) == device_of(iso_staging)
      room = same ? folder_free : Math.min(folder_free, staging_free)
      Math.max(room - ISO_SPARE_BYTES, 0_i64)
    end

    private def iso_announced_size(url : String) : Int64?
      image_fetcher.get(url, guard: iso_guard) { |response| response.headers["Content-Length"]?.try(&.to_i64?) }
    end

    private def iso_guard : Proc(String, Nil)
      ->(url : String) { check_iso_url!(url); nil }
    end

    private def check_iso_url!(url : String) : Nil
      uri = URI.parse(url)
      raise Error.new("ISO links have to start with https://") unless uri.scheme == "https"
      host = uri.host.presence || raise Error.new("#{url} has no server name in it")
      return unless iso_url_check
      addresses = Socket::Addrinfo.resolve(host, uri.port || 443, type: Socket::Type::STREAM)
      addresses.each do |info|
        ip = info.ip_address
        if ip.loopback? || ip.link_local? || ip.unspecified?
          raise Error.new("#{host} points at #{ip.address}, which is this server or its cloud metadata service. Hot Dish won't download from there")
        end
      end
    rescue error : Socket::Error
      raise Error.new("couldn't look up #{url}: #{error.message}")
    rescue error : URI::Error
      raise Error.new("#{url} isn't a valid link")
    end

    private def iso_user(path : String) : String?
      names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
      names.each do |domain_name|
        result = Virsh.run(["domblklist", domain_name, "--details"], timeout: Virsh::QUICK)
        next unless result.success?
        return domain_name if Parsers::Domblklist.parse(result.stdout).any? { |row| row.source == path }
      end
      nil
    end

    private def device_of(path : String) : UInt64?
      stat = uninitialized LibC::Stat
      return nil unless LibC.stat(path, pointerof(stat)) == 0
      stat.st_dev.to_u64
    end

    private def iso_size_text(bytes : Int64) : String
      gib = bytes / GIB
      gib >= 1 ? "#{gib.round(1)} GB" : "#{(bytes / (1024 * 1024)).round} MB"
    end
  end
end
