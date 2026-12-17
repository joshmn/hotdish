module Hotdish
  class LocalHost < Host
    class IsoProvision
      def initialize(@host : LocalHost)
      end

      def provision_iso(spec : HostTypes::IsoInstallSpec, reporter : Jobs::Reporter) : String
        name = spec.name
        raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
        raise Error.new("firmware has to be uefi or bios") unless {"uefi", "bios"}.includes?(spec.firmware)
        iso = IsoLibrary.new(@host).iso_rule { IsoRules.file!(spec.folder, spec.iso) }
        drivers = spec.drivers_iso.try { |file| IsoLibrary.new(@host).iso_rule { IsoRules.file!(spec.folder, file) } }
        raise Error.new("#{@host.name} already has a VM named #{name}") if @host.domain(name)
        disk = Paths.disk(name)
        raise Error.new("#{disk} already exists, so #{name} can't be created on #{@host.name}") if File.exists?(disk)
        if spec.tpm
          raise Error.new("#{@host.name} can't give VMs a TPM because swtpm isn't installed, run apt install swtpm swtpm-tools on #{@host.name}") unless Process.find_executable("swtpm")
        end
        virt_type = @host.resolve_virt_type(spec.virt_type)
        VirtInstall.cpu_mode(virt_type, spec.cpu_mode)
        osinfo = iso_osinfo(spec.osinfo, reporter)
        Dir.mkdir_p(Paths.disks)
        Dir.mkdir_p(Paths.console_logs)

        reporter.phase("creating an empty #{spec.disk_gb} GB disk")
        Shell.run!("qemu-img", ["create", "-q", "-f", "qcow2", disk, "#{spec.disk_gb}G"], timeout: 5.minutes)
        reporter.check_cancelled!

        reporter.phase("creating the VM on #{virt_type}")
        begin
          args = IsoInstall.args(spec.copy_with(osinfo: osinfo), @host.arch, virt_type, disk, iso, drivers, Paths.console_log(name))
          result = Shell.run!("virt-install", args, timeout: 10.minutes)
          result.stdout.lines.map(&.strip).reject(&.empty?).each { |line| reporter.log(line) }
        rescue error : Exception
          File.delete?(disk) unless @host.domain(name)
          raise error
        end

        begin
          if rules = spec.firewall_rules
            reporter.phase("applying the firewall")
            begin
              @host.set_firewall(name, spec.network.mac, spec.network.addresses, rules)
            rescue error : Host::Error
              reporter.log("couldn't apply the firewall, so #{name} has the basic traffic filter for now: #{error.message}")
              @host.set_ip_filter(name, spec.network.mac, spec.network.addresses)
            end
          else
            reporter.phase("locking the VM to its address")
            @host.set_ip_filter(name, spec.network.mac, spec.network.addresses)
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
        if @host.inventory.domain_up?(name)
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
        known = @host.known_osinfo
        return wanted if known.empty? || known.includes?(wanted)
        fallback = IsoInstall.fallback_osinfo(wanted, known)
        reporter.log("this host's libvirt doesn't know #{wanted}, using #{fallback} instead")
        fallback
      end
    end
  end
end
