module Hotdish
  module Backups
    module Pipeline
      class RestoreDrill
        def initialize(@request : HostTypes::RestoreRequest, @client : S3::Client | S3::UrlReader | Storage, @downloader : RestoreDownloader, @reporter : Jobs::Reporter)
        end

        def call : Nil
          name = @request.target_vm_name
          disk = Paths.disk(name)
          Pipeline::DomainSetup.new.refuse_existing(name, disk)
          Pipeline::DomainSetup.new.refuse_existing_data(@request)
          begin
            ensure_drill_network(@reporter)
            restoring = @downloader.download_disk(disk)
            @reporter.check_cancelled!
            File.rename(restoring, disk)
            Pipeline::DomainSetup.new.fetch_data_disks(@request, @downloader, @reporter)
            @reporter.phase("creating the drill vm")
            interface = DomainXml::Interface.new("network", LocalPipeline::DRILL_NETWORK)
            Pipeline::DomainSetup.new.define_and_start(@request, @client, MacAddress.random, interface, false, @reporter)
            Pipeline::AgentWait.new.maybe_wait_for_agent(@request, name, @reporter)
            @reporter.log(@request.wait_for_agent ? "drill VM #{name} booted and the guest agent answered" : "drill VM #{name} started")
          ensure
            @reporter.log("removing drill VM #{name}")
            Pipeline::DomainSetup.new.discard_domain(name, disk, @request)
          end
        end

        private def ensure_drill_network(reporter : Jobs::Reporter) : Nil
          unless Virsh.network_exists?(LocalPipeline::DRILL_NETWORK)
            reporter.log("creating the isolated #{LocalPipeline::DRILL_NETWORK} network for drills")
            path = File.join(Paths.scratch, "#{LocalPipeline::DRILL_NETWORK}.xml")
            xml = LocalHost::NetworkXML.render(LocalPipeline::DRILL_NETWORK, LocalPipeline::DRILL_BRIDGE)
            File.write(path, xml, perm: 0o600)
            begin
              Virsh.run!(["net-define", path])
            ensure
              File.delete?(path)
            end
          end
          Virsh.run!(["net-start", LocalPipeline::DRILL_NETWORK]) unless Virsh.network_active?(LocalPipeline::DRILL_NETWORK)
          Virsh.run(["net-autostart", LocalPipeline::DRILL_NETWORK])
        end
      end
    end
  end
end
