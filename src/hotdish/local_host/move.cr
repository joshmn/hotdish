require "json"
require "./local_host"
require "./move_wire"
require "../backups/domain_xml"
require "../backups/disk"
require "../guest_net/keyfile"
require "../os_profiles"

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
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      disk = begin
        Backups::DomainXml.primary_disk(xml, Paths.disk(name))
      rescue error : Backups::Error
        raise Error.new("#{name}: #{error.message}")
      end
      path = disk.source || raise Error.new("#{name}'s disk has no file behind it, so it can't be copied")
      raise Error.new("#{name}'s disk #{path} is missing") unless File.exists?(path)
      reclaim_disks(name) unless domain_up?(name)
      info = move_image_info(path, shared: true)
      HostTypes::MoveSource.new(xml, path, info[0], File.size(path).to_i64, info[1], info[2])
    end

    def move_receive(request : HostTypes::MoveReceive, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      return MoveWire.receive(request, nil, reporter) if request.probe?
      name = request.vm_name
      check_move_name!(name)
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      Dir.mkdir_p(Paths.disks)
      final = Paths.disk(name)
      raise Error.new("#{@name} already has a disk at #{final}, so #{name} can't be copied there") if File.exists?(final)
      free = move_free_bytes
      needed = request.expected_bytes + MOVE_SPARE
      if free < needed
        raise Error.new("#{@name} has #{Backups.human_bytes(free)} free for disks and #{name}'s disk needs #{Backups.human_bytes(needed)} with room to spare")
      end
      staged = final + MOVE_STAGED
      File.delete?(staged)
      MoveWire.receive(request, staged, reporter)
    end

    def move_send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      unless request.probe?
        name = request.vm_name
        check_move_name!(name)
        info = domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
        raise Error.new("#{name} is still running on #{@name}, it has to be off before its disk can be copied") unless info.state.shut_off?
        path = request.disk_path || raise Error.new("the panel didn't say which disk to send")
        raise Error.new("#{path} isn't #{name}'s disk, refusing to send it") unless disk_sources(name).includes?(path)
        reclaim_disks(name)
      end
      MoveWire.send(request, reporter)
    end

    def move_place(request : HostTypes::MovePlace) : String
      name = request.vm_name
      check_move_name!(name)
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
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

    def move_discard(name : String, domain : Bool) : Nil
      check_move_name!(name)
      MoveWire.abort(name)
      File.delete?(Paths.disk(name) + MOVE_STAGED)
      remove_domain(name) if domain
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
