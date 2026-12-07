require "../host"

module Hotdish
  class FakeHost < Host
    def import_survey(names : Array(String)) : HostTypes::ImportSurvey
      looks = names.compact_map do |name|
        found = @mutex.synchronize { @domains[name]? }
        next unless found
        info = found.to_info
        up = info.state.up?
        disk = HostTypes::ImportDisk.new("vda", "/var/lib/libvirt/images/#{name}.qcow2", false, found.disk_gb * 1024 * 1024 * 1024)
        nic = HostTypes::ImportNic.new(found.mac, "br0", nil)
        look = HostTypes::ImportLook.new(info, [disk], [nic], up)
        next look unless up
        prefix = found.address.split('.')[0, 3].join('.')
        look.copy_with(
          os_id: "ubuntu",
          os_version: "24.04",
          os_name: "Ubuntu 24.04.1 LTS",
          users: ["ubuntu"],
          interfaces: [HostTypes::GuestInterface.new("eth0", found.mac, ["#{found.address}/24"])],
          gateway: "#{prefix}.1"
        )
      end
      HostTypes::ImportSurvey.new(looks, ["/etc/cron.d/vmctl runs: */5 * * * * root /usr/local/bin/vmctl.sh sync"])
    end

    def import_domain(spec : HostTypes::ImportSpec, reporter : Jobs::Reporter) : String
      found = @mutex.synchronize { @domains[spec.name]? } || raise NotFound.new("no VM named #{spec.name} on #{@name}")
      raise Error.new("#{spec.name} changed since you looked at it, look again") unless found.uuid == spec.uuid
      spec.disks.each do |disk|
        reporter.phase("copying #{disk.target} while #{spec.name} keeps running")
        nap(2.0)
      end
      @mutex.synchronize { found.autostart = true }
      "<domain type='kvm'><name>#{spec.name}</name><uuid>#{spec.uuid}</uuid></domain>"
    end

    def import_revert(name : String, xml : String) : Nil
      @mutex.synchronize { @domains[name]? } || raise NotFound.new("no VM named #{name} on #{@name}")
    end
  end
end
