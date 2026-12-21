module Hotdish
  module Backups
    module Pipeline
      class DomainSetup
        def refuse_existing(name : String, disk : String) : Nil
          raise Error.new("libvirt already has a domain named #{name}") if Virsh.exists?(name)
          raise Error.new("#{disk} is already there") if File.exists?(disk)
        end

        def refuse_existing_data(request : HostTypes::RestoreRequest) : Nil
          request.data_disks.each do |data|
            path = Paths.data_disk(request.target_vm_name, data.name)
            raise Error.new("#{path} is already there") if File.exists?(path)
          end
        end

        def fetch_data_disks(request : HostTypes::RestoreRequest, downloader : RestoreDownloader, reporter : Jobs::Reporter) : Nil
          request.data_disks.each do |data|
            path = Paths.data_disk(request.target_vm_name, data.name)
            restoring = downloader.download_data_disk(data, path)
            reporter.check_cancelled!
            File.rename(restoring, path)
          end
        end

        private def restored_data_disks(request : HostTypes::RestoreRequest, source_xml : String) : Array(DomainXml::DataDisk)
          targets = begin
            DomainXml.data_disks(source_xml, DomainXml.primary_disk(source_xml)).to_h { |disk| {disk.name, disk.target} }
          rescue Error
            {} of String => String
          end
          letters = ("b".."z").map { |letter| "vd#{letter}" }
          used = Set(String).new
          request.data_disks.map do |data|
            target = targets[data.name]?
            target = nil if target && used.includes?(target)
            target ||= letters.find { |candidate| !used.includes?(candidate) && !targets.values.includes?(candidate) } || raise Error.new("there are too many extra disks to restore")
            used << target
            DomainXml::DataDisk.new(data.name, target, Paths.data_disk(request.target_vm_name, data.name))
          end
        end

        def define_and_start(request : HostTypes::RestoreRequest, client : S3::Client | S3::UrlReader | Storage, mac : String, interface : DomainXml::Interface, persistent : Bool, reporter : Jobs::Reporter) : Nil
          name = request.target_vm_name
          source = client.get(request.object_prefix + Naming::DOMAIN_OBJECT, 1_i64 * 1024 * 1024)
          Dir.mkdir_p(Paths.console_logs)
          options = DomainXml::Options.new(
            name: name,
            mac: mac,
            disk_path: Paths.disk(name),
            console_log: Paths.console_log(name),
            vcpus: request.vcpus,
            ram_mb: request.ram_mb,
            interface: interface,
            nvram_path: "/var/lib/libvirt/qemu/nvram/#{name}_VARS.fd",
            data_disks: restored_data_disks(request, source)
          )
          options = TrafficControl.fit(options, source, name) { |line| reporter.log(line) }
          path = File.join(Paths.scratch, "#{name}-domain.xml")
          File.write(path, DomainXml.rewrite(source, options), perm: 0o600)
          begin
            Virsh.define(path)
          ensure
            File.delete?(path)
          end
          Virsh.autostart(name) if persistent
          reporter.phase("starting vm")
          Virsh.start(name)
        end

        def discard_domain(name : String, disk : String, request : HostTypes::RestoreRequest) : Nil
          Virsh.destroy(name)
          Virsh.undefine(name)
          File.delete?(disk)
          File.delete?(disk + RestoreDownloader::RESTORING_SUFFIX)
          request.data_disks.each do |data|
            path = Paths.data_disk(name, data.name)
            File.delete?(path)
            File.delete?(path + RestoreDownloader::RESTORING_SUFFIX)
          end
          File.delete?(Paths.console_log(name))
        rescue ex
          Log.warn { "couldn't remove everything left over from #{name}: #{ex.message}" }
        end
      end
    end
  end
end
