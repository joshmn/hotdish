require "json"
require "./local_host"
require "./move_wire"
require "../backups/domain_xml"
require "../backups/disk"
require "../guest_net/keyfile"
require "../os_profiles"
require "../disk_owner"
require "./snapshots"
require "./move_snapshot_xml"

module Hotdish
  class LocalHost < Host
    MOVE_STAGED       = ".moving"
    MOVE_NETPLAN_PATH = "/etc/netplan/50-hotdish.yaml"
    MOVE_NETWORK_FIX  = "if [ -f /etc/netplan/50-cloud-init.yaml ]; then mv -f /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.hotdish-old; fi; rm -f /etc/netplan/60-hotdish-private-*.yaml"
    MOVE_SPARE        = 1024_i64 * 1024 * 1024
    MOVE_SKIP_LINKS   = {"lo", "tailscale", "virbr", "docker", "br-", "veth", "hdp", "hdrill", "hdbr", "hdvlan", "vnet", "cni", "flannel", "lxc", "lxd"}

    property customize_timeout : Time::Span = 15.minutes

    def move_info : HostTypes::MoveInfo
      HostTypes::MoveInfo.new(move_tailscale_address, move_addresses, move_free_bytes)
    end

    def move_source(name : String) : HostTypes::MoveSource
      check_move_name!(name)
      disk_settler.settle_disks(name)
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      disk = begin
        Backups::DomainXml.primary_disk(xml, Paths.disk(name))
      rescue error : Backups::Error
        raise Error.new("#{name}: #{error.message}")
      end
      path = disk.source || raise Error.new("#{name}'s disk has no file behind it, so it can't be copied")
      raise Error.new("#{name}'s disk #{path} is missing") unless File.exists?(path)
      up = domain_up?(name)
      disk_settler.reclaim_disks(name) unless up
      foreign = move_foreign_snapshots(name)
      unless foreign.empty?
        raise Error.new("#{name} has snapshots Hot Dish didn't make (#{foreign.join(", ")}), so it can't move, delete them with virsh on #{@name} first")
      end
      entries = SnapshotStore.new.snapshot_entries(name)
      files = move_files(name, xml, disk, entries, up)
      snapshots = entries.map { |entry| HostTypes::MoveSnapshot.new(entry.name, Virsh.run!(["snapshot-dumpxml", name, entry.name], timeout: Virsh::QUICK).stdout) }
      main = files.select { |file| file.drive == disk.target }
      HostTypes::MoveSource.new(xml, path, main.last.format, File.size(path).to_i64, main.last.virtual_bytes, main.first.backing, files, snapshots)
    end

    private def move_foreign_snapshots(name : String) : Array(String)
      listed = Virsh.run(["snapshot-list", name, "--name"], timeout: Virsh::QUICK)
      return [] of String unless listed.success?
      Parsers::SnapshotXml.names(listed.stdout).reject { |snapshot| SNAPSHOT_NAME.matches?(snapshot) }
    end

    private def move_files(name : String, xml : String, primary : Backups::DomainXml::Disk, entries : Array(Parsers::SnapshotXml::Entry), up : Bool) : Array(HostTypes::MoveFile)
      drives = [{primary.target, primary.source.not_nil!}]
      Backups::DomainXml.data_disks(xml, primary).each { |disk| drives << {disk.target, disk.path} }
      files = [] of HostTypes::MoveFile
      drives.each do |target, top|
        overlays = entries.compact_map(&.disks[target]?)
        base = DiskPlaces.path(name, SnapshotStore.new.snapshot_base(entries, target) || top)
        if !overlays.empty? && DiskPlaces.outside?(name, base)
          raise Error.new("#{name}'s disk #{target} lives outside Hot Dish's folder, so delete its snapshots before moving it")
        end
        chain = [base] + overlays
        unless chain.last == top
          raise Error.new("#{name}'s disk #{target} runs from #{File.basename(top)}, but its snapshots end at #{File.basename(chain.last)}, so the files don't line up")
        end
        chain.each_with_index do |path, index|
          check_move_file!(name, path)
          raise Error.new("#{File.basename(path)} is missing, so #{name} can't move") unless File.exists?(path)
          format, virtual, backing = DiskPlaces.outside?(name, path) ? move_source_info(name, path) : move_layer_info(name, target, path, up, index > 0 ? chain[index - 1] : nil, index == chain.size - 1)
          below = backing && index > 0 && File.basename(backing) == File.basename(chain[index - 1]) ? File.basename(backing) : backing
          files << HostTypes::MoveFile.new(File.basename(DiskPlaces.home(name, path)), path, File.size(path).to_i64, virtual, format, target, below, index == chain.size - 1)
        end
      end
      files
    end

    private def move_source_info(name : String, path : String) : {String, Int64, String?}
      place = DiskPlaces.for(name).find { |found| found.source == path }
      return move_image_info(path, shared: true) unless place
      {"qcow2", disk_inventory.current_size(name, place.target), nil}
    end

    private def move_layer_info(name : String, target : String, path : String, up : Bool, below : String?, top : Bool) : {String, Int64, String?}
      move_image_info(path, shared: true)
    rescue error : Error
      raise error unless up
      {"qcow2", top ? disk_inventory.current_size(name, target) : 0_i64, below}
    end

    private def check_move_file!(name : String, path : String) : Nil
      return if DiskPlaces.outside?(name, path)
      unless File.dirname(path) == Paths.disks && DiskOwner::FILE_NAME.match(File.basename(path)).try(&.[1]) == name
        raise Error.new("#{path} isn't one of #{name}'s disk files in #{Paths.disks}, so it can't be copied")
      end
    end

    private def move_name!(name : String, file : String) : Nil
      unless DiskOwner::FILE_NAME.match(file).try(&.[1]) == name && File.basename(file) == file
        raise Error.new("#{file} isn't a file name #{name}'s disks can have, refusing it")
      end
    end

    def move_receive(request : HostTypes::MoveReceive, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      return MoveWire.receive(request, nil, reporter) if request.probe?
      name = request.vm_name
      check_move_name!(name)
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      Dir.mkdir_p(Paths.disks)
      final = Paths.disk(name)
      raise Error.new("#{@name} already has a disk at #{final}, so #{name} can't be copied there") if File.exists?(final)
      names = request.files.map(&.name)
      names.each { |file| move_name!(name, file) }
      raise Error.new("the panel listed the same file twice for #{name}") unless names.uniq.size == names.size
      names.each do |file|
        path = File.join(Paths.disks, file)
        raise Error.new("#{@name} already has #{path}, so #{name} can't be copied there") if File.exists?(path)
      end
      free = move_free_bytes
      needed = (request.files.empty? ? request.expected_bytes : request.files.sum(0_i64, &.bytes)) + MOVE_SPARE
      if free < needed
        raise Error.new("#{@name} has #{Backups.human_bytes(free)} free for disks, but #{name}'s #{request.files.size > 1 ? "disks need" : "disk needs"} #{Backups.human_bytes(needed)} including some spare room")
      end
      if request.files.empty?
        staged = final + MOVE_STAGED
        File.delete?(staged)
        return MoveWire.receive(request, staged, reporter)
      end
      paths = names.map { |file| File.join(Paths.disks, file) + MOVE_STAGED }
      paths.each { |path| File.delete?(path) }
      MoveWire.receive(request, nil, reporter, paths)
    end

    def move_send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      unless request.probe?
        name = request.vm_name
        check_move_name!(name)
        info = domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
        raise Error.new("#{name} is still running on #{@name}, it has to be off before its disk can be copied") unless info.state.shut_off?
        if request.files.empty?
          path = request.disk_path || raise Error.new("the panel didn't say which disk to send")
          raise Error.new("#{path} isn't #{name}'s disk, refusing to send it") unless disk_sources(name).includes?(path)
        else
          owned = DiskOwner.files(name) + DiskPlaces.for(name).map(&.source)
          request.files.each do |file|
            move_name!(name, file.name)
            unless owned.includes?(file.path) && File.basename(DiskPlaces.home(name, file.path)) == file.name
              raise Error.new("#{file.path} isn't one of #{name}'s disk files, refusing to send it")
            end
          end
        end
        disk_settler.reclaim_disks(name)
      end
      MoveWire.send(request, reporter)
    end

    def move_place(request : HostTypes::MovePlace) : String
      name = request.vm_name
      check_move_name!(name)
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      return move_place_files(request) unless request.files.empty?
      final = Paths.disk(name)
      staged = final + MOVE_STAGED
      raise Error.new("the copy of #{name}'s disk isn't on #{@name}, so there is nothing to set up") unless File.exists?(staged)
      raise Error.new("#{@name} already has a disk at #{final}") if File.exists?(final)
      size = File.size(staged).to_i64
      raise Error.new("the copy of #{name}'s disk is #{size} bytes, expected #{request.bytes}") unless size == request.bytes
      format, virtual, backing = move_image_info(staged, shared: false)
      raise Error.new("the copy of #{name}'s disk is #{format}, expected qcow2") unless format == "qcow2"
      raise Error.new("the copy of #{name}'s disk points at another file (#{backing}), refusing to use it") if backing
      raise Error.new("the copy of #{name}'s disk has a virtual size of #{virtual} bytes, expected #{request.virtual_bytes}") unless virtual == request.virtual_bytes
      write_move_network(name, staged, request.netplan, request.guest_network)
      File.rename(staged, final)
      network = request.network
      options = Backups::DomainXml::Options.new(
        name: name,
        mac: network.mac,
        disk_path: final,
        console_log: Paths.console_log(name),
        vcpus: request.vcpus,
        ram_mb: request.ram_mb,
        interface: Backups::DomainXml::Interface.new("bridge", network.bridge, network.main.ipv6? ? nil : network.address),
        nvram_path: "/var/lib/libvirt/qemu/nvram/#{name}_VARS.fd",
        uuid: request.uuid,
        domain_type: resolve_virt_type("auto")
      )
      xml = begin
        options = TrafficControl.fit(options, request.xml, name) { |line| Log.warn { line } }
        Backups::DomainXml.rewrite(request.xml, options)
      rescue error : Backups::Error
        raise Error.new("#{name}: #{error.message}")
      end
      Dir.mkdir_p(Paths.console_logs)
      Virsh.run!(["define", "/dev/stdin"], input: xml)
      Virsh.run!(["autostart", name])
      Virsh.run!(["domuuid", name], timeout: Virsh::QUICK).stdout.strip
    end

    def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
      check_move_name!(name)
      MoveWire.abort(name)
      File.delete?(Paths.disk(name) + MOVE_STAGED)
      listed = files || [] of String
      listed.each { |file| move_name!(name, file) }
      listed.each { |file| File.delete?(File.join(Paths.disks, file) + MOVE_STAGED) }
      return unless domain
      remove_domain(name)
      listed.each do |file|
        path = File.join(Paths.disks, file)
        File.delete?(path)
        disk_inventory.invalidate(path)
      end
    end

    private def move_place_files(request : HostTypes::MovePlace) : String
      name = request.vm_name
      files = request.files
      files.each { |file| move_name!(name, file.name) }
      raise Error.new("the panel listed the same file twice for #{name}") unless files.map(&.name).uniq.size == files.size
      drives = files.group_by(&.drive)
      main_base = File.basename(Paths.disk(name))
      primary = drives.find { |_, chain| chain.first.name == main_base }.try(&.[0]) || raise Error.new("the panel didn't list #{name}'s main disk")
      drives.each do |drive, chain|
        raise Error.new("#{chain.first.name} is the bottom of #{drive} but points at another file") if chain.first.backing
        raise Error.new("the panel listed more than one top layer for #{drive}") unless chain.count(&.top) == 1 && chain.last.top
        chain.each_with_index do |file, index|
          next if index == 0
          raise Error.new("#{file.name} should sit on #{chain[index - 1].name} but the panel said #{file.backing}") unless file.backing == chain[index - 1].name
        end
      end
      files.each do |file|
        final = File.join(Paths.disks, file.name)
        staged = final + MOVE_STAGED
        raise Error.new("the copy of #{file.name} isn't on #{@name}, so there is nothing to set up") unless File.exists?(staged)
        raise Error.new("#{@name} already has #{final}") if File.exists?(final)
        size = File.size(staged).to_i64
        raise Error.new("the copy of #{file.name} is #{size} bytes, expected #{file.bytes}") unless size == file.bytes
        format, virtual, backing = move_image_info(staged, shared: false)
        raise Error.new("the copy of #{file.name} is #{format}, expected qcow2") unless format == "qcow2"
        raise Error.new("the copy of #{file.name} has a virtual size of #{virtual} bytes, expected #{file.virtual_bytes}") unless virtual == file.virtual_bytes
        if expected = file.backing
          raise Error.new("the copy of #{file.name} points at #{backing || "nothing"}, expected #{expected}") unless backing && File.basename(backing) == expected
        elsif backing
          raise Error.new("the copy of #{file.name} points at another file (#{backing}), refusing to use it")
        end
      end
      renamed = [] of String
      defined = false
      begin
        files.reject(&.top).each do |file|
          final = File.join(Paths.disks, file.name)
          File.rename(final + MOVE_STAGED, final)
          renamed << final
        end
        files.each do |file|
          below = file.backing || next
          staged_or_final = File.join(Paths.disks, file.name) + (file.top ? MOVE_STAGED : "")
          _, _, current = move_image_info(staged_or_final, shared: false)
          wanted = File.join(Paths.disks, below)
          next if current == wanted
          Shell.run!("qemu-img", ["rebase", "-u", "-f", "qcow2", "-F", "qcow2", "-b", wanted, staged_or_final], timeout: IMAGE_TIMEOUT)
        end
        main_top = drives[primary].last
        write_move_network(name, File.join(Paths.disks, main_top.name) + MOVE_STAGED, request.netplan, request.guest_network)
        files.select(&.top).each do |file|
          final = File.join(Paths.disks, file.name)
          File.rename(final + MOVE_STAGED, final)
          renamed << final
        end
        primary_disk = Backups::DomainXml.primary_disk(request.xml, Paths.disk(name))
        listed = Backups::DomainXml.data_disks(request.xml, primary_disk)
        extra = drives.keys.reject { |drive| drive == primary }
        unless listed.map(&.target).sort == extra.sort
          raise Error.new("the disks in #{name}'s definition (#{([primary] + listed.map(&.target)).join(", ")}) don't match the files that were copied (#{drives.keys.join(", ")})")
        end
        data_disks = listed.map do |disk|
          Backups::DomainXml::DataDisk.new(disk.name, disk.target, File.join(Paths.disks, drives[disk.target].last.name))
        end
        network = request.network
        options = Backups::DomainXml::Options.new(
          name: name,
          mac: network.mac,
          disk_path: File.join(Paths.disks, main_top.name),
          console_log: Paths.console_log(name),
          vcpus: request.vcpus,
          ram_mb: request.ram_mb,
          interface: Backups::DomainXml::Interface.new("bridge", network.bridge, network.main.ipv6? ? nil : network.address),
          nvram_path: "/var/lib/libvirt/qemu/nvram/#{name}_VARS.fd",
          uuid: request.uuid,
          domain_type: resolve_virt_type("auto"),
          data_disks: data_disks
        )
        xml = begin
          options = TrafficControl.fit(options, request.xml, name) { |line| Log.warn { line } }
          Backups::DomainXml.rewrite(request.xml, options)
        rescue error : Backups::Error
          raise Error.new("#{name}: #{error.message}")
        end
        Dir.mkdir_p(Paths.console_logs)
        Virsh.run!(["define", "/dev/stdin"], input: xml)
        defined = true
        redefine_move_snapshots(name, request.snapshots, files.map(&.name).to_set)
        Virsh.run!(["autostart", name])
        Virsh.run!(["domuuid", name], timeout: Virsh::QUICK).stdout.strip
      rescue error
        if defined
          undone = Virsh.run(["undefine", name, "--nvram", "--snapshots-metadata", "--checkpoints-metadata"])
          Log.warn { "couldn't undefine the half-made #{name}: #{undone.stderr.strip}" } unless undone.success?
        end
        renamed.reverse_each do |final|
          File.rename(final, final + MOVE_STAGED) if File.exists?(final)
        rescue rename_error
          Log.warn { "couldn't rename #{final} back to its staged name: #{rename_error.message}" }
        end
        raise error
      end
    end

    private def redefine_move_snapshots(name : String, snapshots : Array(HostTypes::MoveSnapshot), files : Set(String)) : Nil
      return if snapshots.empty?
      domain_xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      snapshots.each_with_index do |snapshot, index|
        xml = MoveSnapshotXml.prepare(snapshot, domain_xml, files)
        args = ["snapshot-create", name, "/dev/stdin", "--redefine"]
        args << "--current" if index == snapshots.size - 1
        Virsh.run!(args, input: xml, timeout: Virsh::QUICK)
      end
      have = SnapshotStore.new.snapshot_entries(name).map(&.name)
      wanted = snapshots.map(&.name)
      unless have == wanted
        raise Error.new("libvirt on #{@name} lists #{name}'s snapshots as #{have.join(", ").presence || "none"} after setting them up, expected #{wanted.join(", ")}")
      end
    end

    private def check_move_name!(name : String) : Nil
      raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
    end

    private def move_image_info(path : String, shared : Bool) : {String, Int64, String?}
      args = ["info", "--output=json"]
      args << "-U" if shared
      args << path
      result = Shell.run("qemu-img", args, timeout: 2.minutes)
      raise Error.new("couldn't read #{path}: #{result.stderr.strip.lines.last? || "exit #{result.exit_code}"}") unless result.success?
      json = JSON.parse(result.stdout)
      backing = json["full-backing-filename"]?.try(&.as_s?) || json["backing-filename"]?.try(&.as_s?)
      {json["format"].as_s, json["virtual-size"].as_i64, backing}
    rescue error : JSON::ParseException | KeyError | TypeCastError
      raise Error.new("couldn't read #{path} as a disk image: #{error.message}")
    end

    private def write_move_network(name : String, disk : String, content : String, kind : String = OsProfiles::NETPLAN) : Nil
      return if kind == "none"
      target, fix = if kind == OsProfiles::NETWORK_MANAGER
                      {GuestNet::Keyfile.main_path, "rm -f #{GuestNet::Keyfile::DIRECTORY}/hotdish-private-*.nmconnection"}
                    else
                      {MOVE_NETPLAN_PATH, MOVE_NETWORK_FIX}
                    end
      Dir.mkdir_p(Paths.scratch)
      file = File.join(Paths.scratch, "#{name}-move-network")
      File.write(file, content, perm: 0o600)
      begin
        result = Shell.run("virt-customize", [
          "--no-network", "-a", disk,
          "--run-command", fix,
          "--upload", "#{file}:#{target}",
          "--chmod", "0600:#{target}",
        ], timeout: customize_timeout)
        unless result.success?
          detail = result.stderr.strip.lines.last(3).join(" ").presence || "exit #{result.exit_code}"
          raise Error.new("couldn't write the new network settings into #{name}'s disk: #{detail}")
        end
      ensure
        File.delete?(file)
      end
    end

    private def move_free_bytes : Int64
      Dir.mkdir_p(Paths.disks)
      Backups::Disk.free_bytes(Paths.disks)
    rescue error : Backups::Error | Shell::Error | File::Error
      Log.warn { "couldn't read free space for #{Paths.disks}: #{error.message}" }
      0_i64
    end

    private def move_tailscale_address : String?
      result = Shell.run("ip", ["-4", "-o", "addr", "show", "dev", "tailscale0"], timeout: 5.seconds)
      return nil unless result.success?
      result.stdout.match(/inet (\d+\.\d+\.\d+\.\d+)/).try(&.[1])
    end

    private def move_addresses : Array(String)
      found = [] of String
      route = Shell.run("ip", ["-4", "-o", "route", "get", "1.1.1.1"], timeout: 5.seconds)
      if route.success?
        route.stdout.match(/\bsrc (\d+\.\d+\.\d+\.\d+)/).try { |match| found << match[1] }
      end
      listed = Shell.run("ip", ["-4", "-o", "addr", "show", "scope", "global"], timeout: 5.seconds)
      if listed.success?
        listed.stdout.each_line do |line|
          parts = line.split
          next unless parts.size > 3
          link = parts[1]
          next if MOVE_SKIP_LINKS.any? { |prefix| link.starts_with?(prefix) }
          address = line.match(/\binet (\d+\.\d+\.\d+\.\d+)/).try(&.[1]) || next
          next if address.starts_with?("100.") && (64..127).includes?(address.split('.')[1].to_i)
          found << address
        end
      end
      found.uniq
    end
  end
end
