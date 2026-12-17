module Hotdish
  class LocalHost < Host
    class ImportSurvey
      def initialize(@host : LocalHost)
      end

      def import_survey(names : Array(String)) : HostTypes::ImportSurvey
        looks = names.compact_map { |name| import_look(name) }
        HostTypes::ImportSurvey.new(looks, import_host_notes)
      end

      private def import_look(name : String) : HostTypes::ImportLook?
        info = @host.domain(name) || return
        xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        document = XML.parse(xml, XML::ParserOptions::NONET)
        live = info.state.up? ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : xml
        disks = document.xpath_nodes("/domain/devices/disk[@device='disk' or not(@device)]").compact_map do |node|
          target = node.xpath_node("target").try(&.[]?("dev")) || next
          source = node.xpath_node("source").try { |found| found["file"]? || found["dev"]? } || next
          problem = @host.disk_settler.in_place_problem(live, target, source)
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
        agent_up = info.state.up? && @host.agent.ping(name)
        look = HostTypes::ImportLook.new(info, disks, nics, agent_up, snapshots: names, notes: notes)
        agent_up ? with_guest(look) : look
      rescue error : XML::Error
        raise Error.new("couldn't read #{name}'s definition: #{error.message}")
      end

      private def with_guest(look : HostTypes::ImportLook) : HostTypes::ImportLook
        name = look.info.name
        os = Virsh.agent_command(name, %({"execute":"guest-get-osinfo"}), 5, timeout: Virsh::QUICK)
        info = os.success? ? guest_osinfo(os.stdout) : nil
        result = @host.agent.exec(name, ["/bin/sh", "-c", ImportText::SCRIPT], nil, 30.seconds)
        addresses_text, route_text, users_text = ImportText.sections(result.stdout)
        macs = @host.guest_interfaces(name).to_h { |interface| {interface.name, interface.mac} }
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
        @host.import_note_paths.each do |path|
          files = Dir.exists?(path) ? Dir.children(path).sort.map { |child| File.join(path, child) } : [path]
          files.each do |file|
            next unless File.file?(file)
            text = read_quietly(file) || next
            notes.concat(ImportText.notes(file, text))
          end
        end
        Dir.glob(File.join(@host.proc_root, "[0-9]*", "cmdline")).each do |file|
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
    end
  end
end
