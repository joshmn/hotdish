require "json"
require "xml"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "./virsh"
require "./import_xml"
require "./disk_moves"

module Hotdish
  class LocalHost < Host
    module ImportText
      record Address, interface : String, address : String

      SECTION = "--hotdish--"
      SCRIPT  = "ip -o addr show scope global; echo #{SECTION}; ip route show default; echo #{SECTION}; getent passwd"

      def self.sections(text : String) : {String, String, String}
        parts = text.split(SECTION)
        {parts[0]? || "", parts[1]? || "", parts[2]? || ""}
      end

      def self.addresses(text : String) : Array(Address)
        text.lines.compact_map do |line|
          fields = line.split
          next unless fields.size >= 4 && fields[2].in?("inet", "inet6")
          Address.new(fields[1].rstrip(':'), fields[3])
        end
      end

      def self.gateway(text : String) : String?
        text.each_line do |line|
          fields = line.split
          index = fields.index("via")
          return fields[index + 1]? if fields.first? == "default" && index
        end
        nil
      end

      def self.users(text : String) : Array(String)
        text.lines.compact_map do |line|
          fields = line.strip.split(':')
          next unless fields.size >= 7
          uid = fields[2].to_i? || next
          next unless uid >= 1000 && uid < 60000
          next if fields[6].ends_with?("nologin") || fields[6].ends_with?("false")
          fields[0]
        end
      end

      def self.notes(path : String, text : String) : Array(String)
        text.lines.compact_map do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.starts_with?('#')
          next unless stripped.includes?("virsh") || stripped.includes?("virt-install")
          "#{path} runs: #{stripped[0, 160]}"
        end
      end
    end

    property import_note_paths : Array(String) = ["/etc/crontab", "/etc/cron.d", "/etc/systemd/system"]
    property import_copy_timeout : Time::Span = 24.hours
    property import_poll_interval : Time::Span = 2.seconds

    def import_survey(names : Array(String)) : HostTypes::ImportSurvey
      looks = names.compact_map { |name| import_look(name) }
      HostTypes::ImportSurvey.new(looks, import_host_notes)
    end

    def import_domain(spec : HostTypes::ImportSpec, reporter : Jobs::Reporter) : String
      name = spec.name
      info = domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
      raise Error.new("#{name} changed since you looked at it, look again") unless info.uuid == spec.uuid
      raise Error.new("#{name} has to be running to bring it in") unless info.state.up?
      original = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      Dir.mkdir_p(Paths.disks)
      Dir.mkdir_p(Paths.console_logs)
      spec.disks.each do |disk|
        raise Error.new("#{disk.path} already exists, so #{name} can't be brought in") if File.exists?(disk.path)
      end
      copies = spec.disks.reject(&.source)
      moves = spec.disks.compact_map { |disk| disk.source.try { |source| DiskPlace.new(disk.target, source, disk.path, disk.bytes) } }
      check_in_place!(name, original, moves)
      copied = [] of HostTypes::ImportDiskSpec
      begin
        copies.each do |disk|
          reporter.check_cancelled!
          reporter.phase("copying #{disk.target} while #{name} keeps running")
          copy_disk(name, disk, spec.copy_mib, reporter)
          copied << disk
        end
      rescue error
        copies.each { |disk| File.delete?(disk.path) unless copied.includes?(disk) }
        raise error if copied.empty?
        put_back(name, original, copied, reporter)
        raise error
      end
      begin
        reporter.phase("saving hot dish's setup for #{name}, it takes over at the next restart")
        Virsh.run!(["define", "/dev/stdin"], input: ImportXml.convert(original, copies, Paths.console_log(name), spec.watchdog, spec.return_memory), timeout: Virsh::QUICK)
        enable_vm_features(name)
        Virsh.run!(["autostart", name], timeout: Virsh::QUICK)
        DiskPlaces.save(name, moves)
      rescue error
        DiskPlaces.forget(name)
        put_back(name, original, copies, reporter)
        raise error
      end
      moves.each { |move| reporter.log("#{move.target} stays at #{move.source} and nothing was copied. if it's on the same filesystem it moves into hot dish's folder the next time hot dish starts #{name}") }
      copies.each { |disk| reporter.log("the old disk for #{disk.target} is still on #{@name}, delete it when you're sure #{name} is fine") }
      ImportXml.repoint(original, copies)
    end

    def import_revert(name : String, xml : String) : Nil
      current = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      Virsh.run!(["define", "/dev/stdin"], input: ImportXml.follow_disks(xml, current, Paths.disks), timeout: Virsh::QUICK)
      ignoring_not_running(Virsh.run(["destroy", name]))
      Virsh.run!(["start", name])
    end

    private def check_in_place!(name : String, xml : String, moves : Array(DiskPlace)) : Nil
      return if moves.empty?
      live = Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout
      moves.each do |move|
        raise Error.new("#{name}'s disk #{move.target} isn't #{move.source} anymore, look again") unless Parsers::DiskXml.chain(xml, move.target) == [move.source]
        problem = in_place_problem(live, move.target, move.source)
        raise Error.new("#{name}'s disk #{move.target} can't stay in place, look again: #{problem}") if problem
      end
    end

    private def import_look(name : String) : HostTypes::ImportLook?
      info = domain(name) || return
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      document = XML.parse(xml, XML::ParserOptions::NONET)
      live = info.state.up? ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : xml
      disks = document.xpath_nodes("/domain/devices/disk[@device='disk' or not(@device)]").compact_map do |node|
        target = node.xpath_node("target").try(&.[]?("dev")) || next
        source = node.xpath_node("source").try { |found| found["file"]? || found["dev"]? } || next
        problem = in_place_problem(live, target, source)
        HostTypes::ImportDisk.new(target, source, node["type"]? == "block", disk_capacity(name, target), node.xpath_node("serial").try(&.content.strip), problem.nil?, problem)
      end
      nics = document.xpath_nodes("/domain/devices/interface").compact_map do |node|
        mac = node.xpath_node("mac").try(&.[]?("address")) || next
        source = node.xpath_node("source")
        HostTypes::ImportNic.new(mac.downcase, source.try(&.[]?("bridge")), source.try(&.[]?("network")))
      end
      notes = [] of String
      notes << "it has PCI or USB devices passed through, which Hot Dish leaves as they are but can't move to another host" if document.xpath_node("/domain/devices/hostdev")
      notes << "it has a CD attached, which stays attached" if document.xpath_nodes("/domain/devices/disk[@device='cdrom']/source").size > 0
      notes << "its display is SPICE, which becomes VNC so it works in Hot Dish's console" if document.xpath_node("/domain/devices/graphics[@type='spice']")
      snapshots = Virsh.run(["snapshot-list", name, "--name"], timeout: Virsh::QUICK)
      names = snapshots.success? ? snapshots.stdout.lines.map(&.strip).reject(&.empty?) : [] of String
      agent_up = info.state.up? && agent.ping(name)
      look = HostTypes::ImportLook.new(info, disks, nics, agent_up, snapshots: names, notes: notes)
      agent_up ? with_guest(look) : look
    rescue error : XML::Error
      raise Error.new("couldn't read #{name}'s definition: #{error.message}")
    end

    private def with_guest(look : HostTypes::ImportLook) : HostTypes::ImportLook
      name = look.info.name
      os = Virsh.agent_command(name, %({"execute":"guest-get-osinfo"}), 5, timeout: Virsh::QUICK)
      info = os.success? ? guest_osinfo(os.stdout) : nil
      result = agent.exec(name, ["/bin/sh", "-c", ImportText::SCRIPT], nil, 30.seconds)
      addresses_text, route_text, users_text = ImportText.sections(result.stdout)
      macs = guest_interfaces(name).to_h { |interface| {interface.name, interface.mac} }
      grouped = ImportText.addresses(addresses_text).group_by(&.interface)
      interfaces = grouped.map { |interface, entries| HostTypes::GuestInterface.new(interface, macs[interface]?, entries.map(&.address)) }
      look.copy_with(
        os_id: info.try(&.["id"]?.try(&.as_s?)),
        os_version: info.try(&.["version-id"]?.try(&.as_s?)),
        os_name: info.try(&.["pretty-name"]?.try(&.as_s?)),
        users: ImportText.users(users_text),
        interfaces: interfaces,
        gateway: ImportText.gateway(route_text)
      )
    rescue error : Host::Error
      look.copy_with(notes: look.notes + ["the guest agent answered but couldn't run commands: #{error.message}"])
    end

    private def import_host_notes : Array(String)
      notes = [] of String
      import_note_paths.each do |path|
        files = Dir.exists?(path) ? Dir.children(path).sort.map { |child| File.join(path, child) } : [path]
        files.each do |file|
          next unless File.file?(file)
          text = read_quietly(file) || next
          notes.concat(ImportText.notes(file, text))
        end
      end
      Dir.glob(File.join(proc_root, "[0-9]*", "cmdline")).each do |file|
        line = (read_quietly(file) || next).gsub('\0', ' ').strip
        next unless line.includes?("dnsmasq") && !line.includes?("/var/lib/libvirt/dnsmasq")
        notes << "dnsmasq is running outside libvirt (#{line[0, 160]}). If it hands out the VMs' addresses, stop it once they're in Hot Dish"
      end
      notes.uniq
    end

    private def read_quietly(path : String) : String?
      File.read(path)
    rescue File::Error
      nil
    end

    private def guest_osinfo(text : String) : JSON::Any?
      JSON.parse(text)["return"]?
    rescue JSON::ParseException
      nil
    end

    private def disk_capacity(name : String, target : String) : Int64
      result = Virsh.run(["domblkinfo", name, target], timeout: Virsh::QUICK)
      return 0_i64 unless result.success?
      result.stdout.each_line do |line|
        key, _, value = line.partition(":")
        return value.strip.to_i64? || 0_i64 if key.strip == "Capacity"
      end
      0_i64
    end

    private def copy_disk(name : String, disk : HostTypes::ImportDiskSpec, speed : Int32, reporter : Jobs::Reporter) : Nil
      Shell.run!("qemu-img", ["create", "-f", "qcow2", disk.path, disk.bytes.to_s], timeout: Virsh::DEFAULT_TIMEOUT)
      args = ["blockcopy", name, disk.target, "--dest", disk.path, "--format", "qcow2", "--reuse-external", "--transient-job"]
      args += ["--bandwidth", speed.to_s] if speed > 0
      started = Virsh.run(args, timeout: Virsh::DEFAULT_TIMEOUT)
      unless started.success?
        File.delete?(disk.path)
        raise Virsh.failure(started)
      end
      begin
        follow_copy(name, disk, reporter)
      rescue error
        Virsh.run(["blockjob", name, disk.target, "--abort"], timeout: Virsh::QUICK)
        File.delete?(disk.path)
        raise error
      end
    end

    private def follow_copy(name : String, disk : HostTypes::ImportDiskSpec, reporter : Jobs::Reporter) : Nil
      label = "copying #{disk.target} while #{name} keeps running"
      started = Time.instant
      tenths = 0
      pivots = 0
      loop do
        reporter.check_cancelled!
        raise Error.new("Hot Dish is shutting down") if Runtime.stopping?
        raise Error.new("copying #{disk.target} of #{name} didn't finish in #{import_copy_timeout.total_hours.to_i} hours") if Time.instant - started >= import_copy_timeout
        polled = Virsh.run(["blockjob", name, disk.target, "--raw"], timeout: Virsh::QUICK)
        text = polled.stdout + polled.stderr
        raise Error.new("the copy of #{disk.target} on #{name} stopped before it finished") if Parsers::BlockJob.none?(text)
        ready, tenths = report_copy(text, label, disk.target, started, tenths, reporter)
        if ready
          reporter.log("#{disk.target} is copied, switching #{name} over to the copy") if pivots.zero?
          pivot = Virsh.run(["blockjob", name, disk.target, "--pivot"], timeout: Virsh::DEFAULT_TIMEOUT)
          return if pivot.success?
          pivots += 1
          raise Virsh.failure(pivot) unless PIVOT_RETRY_PATTERN.matches?(pivot.stderr) && pivots < PIVOT_RETRIES
        end
        sleep import_poll_interval
      end
    end

    private def report_copy(text : String, label : String, target : String, started : Time::Instant, tenths : Int32, reporter : Jobs::Reporter) : {Bool, Int32}
      if counts = Parsers::BlockJob.bytes(text)
        done, total = counts
        elapsed = (Time.instant - started).total_seconds
        reporter.progress(label, bytes_done: done, bytes_total: total, rate: elapsed >= 1 ? (done / elapsed).to_i64 : nil)
        {total > 0 && done >= total, note_copy(target, done, total, tenths, reporter)}
      elsif percent = Parsers::BlockJob.percent(text)
        reporter.progress(label, percent.to_f)
        {percent >= 100, tenths}
      else
        {false, tenths}
      end
    end

    private def note_copy(target : String, done : Int64, total : Int64, tenths : Int32, reporter : Jobs::Reporter) : Int32
      return tenths unless total > 0
      reached = (done * 10 // total).clamp(0, 10).to_i
      return tenths unless reached > tenths && reached < 10
      reporter.log("#{target}: #{reached * 10}% copied, #{gib(done)} of #{gib(total)}")
      reached
    end

    private def gib(value : Int64) : String
      "#{(value / 1024.0 ** 3).round(1)} GB"
    end

    private def put_back(name : String, original : String, copied : Array(HostTypes::ImportDiskSpec), reporter : Jobs::Reporter) : Nil
      reporter.log("putting #{name} back the way it was, on the copied disks so nothing written since is lost")
      Virsh.run!(["define", "/dev/stdin"], input: ImportXml.repoint(original, copied), timeout: Virsh::QUICK)
      Virsh.run(["start", name]) unless domain_up?(name)
    rescue error
      reporter.log("couldn't put #{name} back: #{error.message}")
    end
  end
end
