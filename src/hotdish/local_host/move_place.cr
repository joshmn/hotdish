module Hotdish
  class LocalHost < Host
    class MovePlace
      def initialize(@host : LocalHost)
      end

      def move_place(request : HostTypes::MovePlace) : String
        name = request.vm_name
        MoveStaging.new.check_move_name!(name)
        raise Error.new("#{@host.name} already has a VM named #{name}") if @host.domain(name)
        return move_place_files(request) unless request.files.empty?
        final = Paths.disk(name)
        staged = final + MOVE_STAGED
        raise Error.new("the copy of #{name}'s disk isn't on #{@host.name}, so there is nothing to set up") unless File.exists?(staged)
        raise Error.new("#{@host.name} already has a disk at #{final}") if File.exists?(final)
        size = File.size(staged).to_i64
        raise Error.new("the copy of #{name}'s disk is #{size} bytes, expected #{request.bytes}") unless size == request.bytes
        format, virtual, backing = MoveStaging.new.move_image_info(staged, shared: false)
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
          domain_type: @host.resolve_virt_type("auto")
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

      private def move_place_files(request : HostTypes::MovePlace) : String
        name = request.vm_name
        files = request.files
        files.each { |file| MoveStaging.new.move_name!(name, file.name) }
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
          raise Error.new("the copy of #{file.name} isn't on #{@host.name}, so there is nothing to set up") unless File.exists?(staged)
          raise Error.new("#{@host.name} already has #{final}") if File.exists?(final)
          size = File.size(staged).to_i64
          raise Error.new("the copy of #{file.name} is #{size} bytes, expected #{file.bytes}") unless size == file.bytes
          format, virtual, backing = MoveStaging.new.move_image_info(staged, shared: false)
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
            _, _, current = MoveStaging.new.move_image_info(staged_or_final, shared: false)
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
            domain_type: @host.resolve_virt_type("auto"),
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
          raise Error.new("libvirt on #{@host.name} lists #{name}'s snapshots as #{have.join(", ").presence || "none"} after setting them up, expected #{wanted.join(", ")}")
        end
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
          ], timeout: @host.customize_timeout)
          unless result.success?
            detail = result.stderr.strip.lines.last(3).join(" ").presence || "exit #{result.exit_code}"
            raise Error.new("couldn't write the new network settings into #{name}'s disk: #{detail}")
          end
        ensure
          File.delete?(file)
        end
      end
    end
  end
end
