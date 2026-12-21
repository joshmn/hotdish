module Hotdish
  module Backups
    module Pipeline
      class RestoreAsNew
        def initialize(@request : HostTypes::RestoreRequest, @client : S3::Client | S3::UrlReader | Storage, @downloader : RestoreDownloader, @reporter : Jobs::Reporter)
        end

        def call : Nil
          network = @request.network || raise Error.new("restoring as a new VM needs a network")
          name = @request.target_vm_name
          disk = Paths.disk(name)
          Pipeline::DomainSetup.new.refuse_existing(name, disk)
          Pipeline::DomainSetup.new.refuse_existing_data(@request)
          begin
            restoring = @downloader.download_disk(disk)
            @reporter.check_cancelled!
            File.rename(restoring, disk)
            Pipeline::DomainSetup.new.fetch_data_disks(@request, @downloader, @reporter)
            @reporter.phase("resetting identity")
            reset_identity(name, disk, network, @request.guest_network, @reporter)
            @reporter.phase("creating the vm")
            interface = DomainXml::Interface.new("bridge", network.bridge, network.address.includes?(":") ? nil : network.address)
            Pipeline::DomainSetup.new.define_and_start(@request, @client, network.mac, interface, true, @reporter)
            Pipeline::AgentWait.new.maybe_wait_for_agent(@request, name, @reporter)
            @reporter.log("restored #{@request.source_vm_name} as the new VM #{name}")
          rescue ex
            @reporter.log("the restore failed, removing #{name}")
            Pipeline::DomainSetup.new.discard_domain(name, disk, @request)
            raise ex
          end
        end

        private def reset_identity(name : String, disk : String, network : HostTypes::NetworkSpec, kind : String = "netplan", reporter : Jobs::Reporter? = nil) : Nil
          args = [
            "--no-network", "-a", disk,
            "--delete", "/var/lib/tailscale/tailscaled.state",
            "--run-command", "rm -f /etc/ssh/ssh_host_*",
            "--truncate", "/etc/machine-id",
          ]
          config = File.join(Paths.scratch, "#{name}-netplan.yaml")
          target = case kind
                   when "networkmanager"
                     File.write(config, RestoreNetwork.keyfile(network), perm: 0o600)
                     GuestNet::Keyfile.main_path
                   when "none"
                     nil
                   else
                     File.write(config, Netplan.render(network), perm: 0o600)
                     "/etc/netplan/50-hotdish.yaml"
                   end
          if target
            args.concat(["--upload", "#{config}:#{target}", "--chmod", "0600:#{target}"])
          else
            reporter.try(&.log("Hot Dish doesn't know how this VM configures its network, so it didn't write the new address. Set it by hand from the Console once the restore finishes"))
          end
          begin
            Shell.run!("virt-customize", args, timeout: 10.minutes)
          ensure
            File.delete?(config)
          end
        end
      end
    end
  end
end
