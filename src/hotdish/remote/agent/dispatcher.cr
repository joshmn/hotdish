require "base64"
require "../remote"
require "../protocol"
require "./reporter"
require "./link"

module Hotdish
  module Remote
    module Agent
      class Dispatcher
        property replay : Proc(Int64, Nil) = ->(_from : Int64) { }
        property config_sync : Proc(AgentConfig, Nil) = ->(_config : AgentConfig) { }
        property upgrade : Proc(String, Nil) = ->(_version : String) { }
        property open_stream : Proc(Protocol::Params::StreamOpen, Nil) = ->(_params : Protocol::Params::StreamOpen) { }
        property call_status : Proc(String, Protocol::CallState) = ->(_id : String) { Protocol::CallState.new("unknown") }
        property repoint : Proc(String, Link) = ->(_url : String) { raise Host::Error.new("this agent can't be pointed at a new panel address"); Link.new("", 0_i64, "") }

        @jobs = {} of Int64 => JobReporter
        @mutex = Mutex.new

        def initialize(@host : Host, @live : Proc(Protocol::JobEvent, Nil), @persist : Proc(Protocol::JobEvent, Nil))
        end

        def handle(request : Protocol::Request) : Protocol::Response | Protocol::ErrorFrame
          Protocol::Response.new(request.id, JSON.parse(invoke(request)))
        rescue error : Jobs::Cancelled
          Protocol::ErrorFrame.new("cancelled", "job cancelled", request.id)
        rescue error : Host::NotFound
          Protocol::ErrorFrame.new("not_found", error.message || "not found", request.id)
        rescue error : Host::AgentUnavailable
          Protocol::ErrorFrame.new("agent_unavailable", error.message || "unavailable", request.id)
        rescue error : JSON::SerializableError | JSON::ParseException
          Protocol::ErrorFrame.new("bad_params", "bad params for #{request.method}: #{error.message}", request.id)
        rescue error
          Log.warn { "#{request.method} failed: #{error.message}" }
          Protocol::ErrorFrame.new("error", error.message || error.class.name, request.id)
        end

        private def params(request : Protocol::Request, type : T.class) : T forall T
          T.from_json(request.params.to_json)
        end

        private def invoke(request : Protocol::Request) : String
          case request.method
          when "list_domains" then @host.list_domains.to_json
          when "domain"       then @host.domain(params(request, Protocol::Params::Name)[:name]).to_json
          when "provision"
            p = params(request, Protocol::Params::Provision)
            job(p[:job_id], "provision", p[:spec].name) { |reporter| @host.provision(p[:spec], reporter) }.to_json
          when "power"
            p = params(request, Protocol::Params::Power)
            @host.power(p[:name], p[:action])
            "null"
          when "set_resources"
            p = params(request, Protocol::Params::SetResources)
            @host.set_resources(p[:name], p[:vcpus], p[:ram_mb])
            "null"
          when "grow_disk"
            p = params(request, Protocol::Params::GrowDisk)
            @host.grow_disk(p[:name], p[:disk_gb])
            "null"
          when "remove_domain"
            @host.remove_domain(params(request, Protocol::Params::Name)[:name])
            "null"
          when "remove_domain_keep"
            @host.remove_domain_keeping_data_disks(params(request, Protocol::Params::Name)[:name])
            "null"
          when "set_ip_filter"
            p = params(request, Protocol::Params::SetIpFilter)
            @host.set_ip_filter(p[:name], p[:mac], p[:addresses])
            "null"
          when "set_firewall"
            p = params(request, Protocol::Params::SetFirewall)
            @host.set_firewall(p[:name], p[:mac], p[:addresses], p[:rules])
            "null"
          when "ensure_private_network"
            @host.ensure_private_network(params(request, Protocol::Params::PrivateNetwork)[:key])
            "null"
          when "remove_private_network"
            @host.remove_private_network(params(request, Protocol::Params::PrivateNetwork)[:key])
            "null"
          when "attach_private_nic"
            p = params(request, Protocol::Params::AttachNic)
            @host.attach_private_nic(p[:name], p[:key], p[:mac])
            "null"
          when "detach_private_nic"
            p = params(request, Protocol::Params::DetachNic)
            @host.detach_private_nic(p[:name], p[:mac])
            "null"
          when "list_snapshots"
            @host.list_snapshots(params(request, Protocol::Params::Name)[:name]).to_json
          when "create_snapshot"
            p = params(request, Protocol::Params::CreateSnapshot)
            @host.create_snapshot(p[:name], p[:snapshot], p[:description]).to_json
          when "revert_snapshot"
            p = params(request, Protocol::Params::SnapshotJob)
            job(p[:job_id], "revert_snapshot", p[:name]) { |reporter| @host.revert_snapshot(p[:name], p[:snapshot], reporter) }
            "null"
          when "delete_snapshot"
            p = params(request, Protocol::Params::SnapshotJob)
            job(p[:job_id], "delete_snapshot", p[:name]) { |reporter| @host.delete_snapshot(p[:name], p[:snapshot], reporter) }
            "null"
          when "delete_all_snapshots"
            p = params(request, Protocol::Params::SnapshotsJob)
            job(p[:job_id], "delete_all_snapshots", p[:name]) { |reporter| @host.delete_all_snapshots(p[:name], reporter) }
            "null"
          when "rescue_enter"
            p = params(request, Protocol::Params::Rescue)
            job(p[:job_id], "rescue_enter", p[:name]) { |reporter| @host.rescue_enter(p[:name], p[:spec], reporter) }.to_json
          when "rescue_boot"
            p = params(request, Protocol::Params::Rescue)
            job(p[:job_id], "rescue_boot", p[:name]) { |reporter| @host.rescue_boot(p[:name], p[:spec], reporter) }
            "null"
          when "rescue_leave"
            p = params(request, Protocol::Params::RescueLeave)
            job(p[:job_id], "rescue_leave", p[:name]) { |reporter| @host.rescue_leave(p[:name], p[:domain_xml], p[:start], reporter) }
            "null"
          when "adopt_info"    then @host.adopt_info(params(request, Protocol::Params::Name)[:name]).to_json
          when "import_survey" then @host.import_survey(params(request, Protocol::Params::ImportSurvey)[:names]).to_json
          when "import_revert"
            p = params(request, Protocol::Params::ImportRevert)
            @host.import_revert(p[:name], p[:xml])
            "null"
          when "import_domain"
            p = params(request, Protocol::Params::ImportDomain)
            job(p[:job_id], "import", p[:spec].name) { |reporter| @host.import_domain(p[:spec], reporter) }.to_json
          when "agent_ping" then @host.agent_ping(params(request, Protocol::Params::Name)[:name]).to_json
          when "exec"
            p = params(request, Protocol::Params::Exec)
            @host.exec(p[:name], p[:argv], p[:input], p[:timeout_seconds].seconds).to_json
          when "write_file"
            p = params(request, Protocol::Params::WriteFile)
            @host.write_file(p[:name], p[:path], p[:content], p[:mode])
            "null"
          when "guest_interfaces"  then @host.guest_interfaces(params(request, Protocol::Params::Name)[:name]).to_json
          when "guest_filesystems" then @host.guest_filesystems(params(request, Protocol::Params::Name)[:name]).to_json
          when "vm_disk_usage"     then @host.vm_disk_usage.to_json
          when "host_stats"        then @host.host_stats.to_json
          when "domain_stats"      then @host.domain_stats.to_json
          when "capacity"          then @host.capacity.to_json
          when "hardware"          then @host.hardware.to_json
          when "backup"
            p = params(request, Protocol::Params::Backup)
            job(p[:job_id], "backup", p[:request].vm_name) { |reporter| @host.backup(p[:request], reporter) }.to_json
          when "restore"
            p = params(request, Protocol::Params::Restore)
            job(p[:job_id], "restore", p[:request].target_vm_name) { |reporter| @host.restore(p[:request], reporter) }
            "null"
          when "restore_urls"
            p = params(request, Protocol::Params::Restore)
            raise Host::Error.new("the panel sent this restore without download links") unless p[:request].urls && p[:request].s3.nil?
            job(p[:job_id], "restore", p[:request].target_vm_name) { |reporter| @host.restore(p[:request], reporter) }
            "null"
          when "restore_chain"
            p = params(request, Protocol::Params::Restore)
            raise Host::Error.new("the panel sent this restore without the earlier backups it builds on") unless p[:request].incremental?
            raise Host::Error.new("the panel sent this restore without S3 keys or download links") unless p[:request].urls || p[:request].s3
            job(p[:job_id], "restore", p[:request].target_vm_name) { |reporter| @host.restore(p[:request], reporter) }
            "null"
          when "restore_urls_ready" then "true"
          when "move_info"          then @host.move_info.to_json
          when "move_source"
            @host.move_source(params(request, Protocol::Params::Name)[:name]).to_json
          when "move_receive"
            p = params(request, Protocol::Params::MoveReceive)
            move_step(p[:job_id], "move_receive", p[:request].vm_name, p[:request].probe?) { |reporter| @host.move_receive(p[:request], reporter) }.to_json
          when "move_send"
            p = params(request, Protocol::Params::MoveSend)
            move_step(p[:job_id], "move_send", p[:request].vm_name, p[:request].probe?) { |reporter| @host.move_send(p[:request], reporter) }.to_json
          when "move_place"
            @host.move_place(params(request, Protocol::Params::MovePlace)[:request]).to_json
          when "move_discard"
            p = params(request, Protocol::Params::MoveDiscard)
            @host.move_discard(p[:name], p[:domain], p[:files])
            "null"
          when "vm_passwords_ready" then @host.sets_vm_passwords?.to_json
          when "set_user_password"
            p = params(request, Protocol::Params::SetUserPassword)
            @host.set_user_password(p[:name], p[:user], p[:password_hash])
            "null"
          when "backup_chains_ready" then @host.backup_chains?.to_json
          when "data_disks_ready"    then @host.data_disks_ready?.to_json
          when "add_data_disk"
            p = params(request, Protocol::Params::DataDiskCall)
            @host.add_data_disk(p[:name], p[:disk]).to_json
          when "grow_data_disk"
            p = params(request, Protocol::Params::DataDiskCall)
            @host.grow_data_disk(p[:name], p[:disk]).to_json
          when "remove_data_disk"
            p = params(request, Protocol::Params::DataDiskCall)
            @host.remove_data_disk(p[:name], p[:disk])
            "null"
          when "features"           then Protocol::AGENT_FEATURES.to_json
          when "iso_folder"         then @host.iso_folder(params(request, Protocol::Params::IsoFolder)[:folder]).to_json
          when "prepare_iso_folder" then @host.prepare_iso_folder(params(request, Protocol::Params::IsoFolder)[:folder]).to_json
          when "download_iso"
            p = params(request, Protocol::Params::DownloadIso)
            job(p[:job_id], "download_iso", nil) { |reporter| @host.download_iso(p[:request], reporter) }.to_json
          when "start_iso_upload" then @host.start_iso_upload(params(request, Protocol::Params::IsoUploadStart)[:upload]).to_json
          when "iso_upload_chunk"
            p = params(request, Protocol::Params::IsoUploadChunk)
            @host.iso_upload_chunk(p[:upload_id], p[:offset], Base64.decode(p[:data])).to_json
          when "finish_iso_upload"
            p = params(request, Protocol::Params::IsoUploadFinish)
            @host.finish_iso_upload(p[:upload], p[:sha256]).to_json
          when "start_panel_bundle"
            p = params(request, Protocol::Params::PanelBundleStart)
            @host.start_panel_bundle(p[:upload_id], p[:size_bytes]).to_json
          when "panel_bundle_chunk"
            p = params(request, Protocol::Params::PanelBundleChunk)
            @host.panel_bundle_chunk(p[:upload_id], p[:offset], Base64.decode(p[:data])).to_json
          when "install_panel"
            p = params(request, Protocol::Params::PanelInstall)
            @host.install_panel(p[:upload_id], p[:sha256], p[:passphrase], p[:agent_port]).to_json
          when "abort_panel_bundle"
            @host.abort_panel_bundle(params(request, Protocol::Params::PanelBundleAbort)[:upload_id])
            "null"
          when "remove_panel"
            @host.remove_panel
            "null"
          when "abort_iso_upload"
            @host.abort_iso_upload(params(request, Protocol::Params::IsoUploadAbort)[:upload_id])
            "null"
          when "delete_iso"
            p = params(request, Protocol::Params::DeleteIso)
            @host.delete_iso(p[:folder], p[:name])
            "null"
          when "provision_iso"
            p = params(request, Protocol::Params::ProvisionIso)
            job(p[:job_id], "provision", p[:spec].name) { |reporter| @host.provision_iso(p[:spec], reporter) }.to_json
          when "eject_iso" then @host.eject_iso(params(request, Protocol::Params::Name)[:name]).to_json
          when "cancel_domain_job"
            @host.cancel_domain_job(params(request, Protocol::Params::Name)[:name])
            "null"
          when "refresh_image"
            p = params(request, Protocol::Params::RefreshImage)
            job(p[:job_id], "refresh_image", nil) { |reporter| @host.refresh_image(p[:image], p[:source_url], p[:checksum_url], reporter) }.to_json
          when "list_images" then @host.list_images.to_json
          when "fetch_image"
            p = params(request, Protocol::Params::FetchImage)
            job(p[:job_id], "fetch_image", nil) { |reporter| @host.fetch_image(p[:image], reporter) }.to_json
          when "delete_image"
            @host.delete_image(params(request, Protocol::Params::DeleteImage)[:file])
            "null"
          when "console_log"
            p = params(request, Protocol::Params::ConsoleLog)
            @host.console_log(p[:name], p[:bytes]).to_json
          when "console_read"
            p = params(request, Protocol::Params::ConsoleRead)
            @host.console_read(p[:name], p[:offset]).to_json
          when "stream_open"
            @open_stream.call(params(request, Protocol::Params::StreamOpen))
            "null"
          when "pending_updates" then @host.pending_updates.to_json
          when "apt_upgrade"
            p = params(request, Protocol::Params::AptUpgrade)
            job(p[:job_id], "apt_upgrade", nil) { |reporter| @host.apt_upgrade(reporter) }
            "null"
          when "reboot_host"
            @host.reboot_host
            "null"
          when "smart"         then @host.smart.to_json
          when "hardening"     then @host.hardening.to_json
          when "tailscale_ssh" then @host.tailscale_ssh.to_json
          when "harden"
            @host.harden(params(request, Protocol::Params::Harden)[:action]).to_json
          when "harden_with"
            p = params(request, Protocol::Params::HardenWith)
            raise Host::Error.new("unknown hardening step #{p[:action]}") unless p[:action] == "apply"
            @host.harden_apply(p[:choices]).to_json
          when "hardening_with"
            @host.hardening(params(request, Protocol::Params::HardeningWith)[:choices]).to_json
          when "set_tailscale_ssh"
            @host.set_tailscale_ssh(params(request, Protocol::Params::TailscaleSsh)[:on]).to_json
          when "vm_firewalls" then @host.vm_firewalls.to_json
          when "set_vm_firewalls"
            @host.set_vm_firewalls(params(request, Protocol::Params::TailscaleSsh)[:on]).to_json
          when "ensure_vlan_bridge"
            p = params(request, Protocol::Params::VlanBridge)
            @host.ensure_vlan_bridge(p[:bridge], p[:vlan]).to_json
          when "prepare_ipv6"
            p = params(request, Protocol::Params::PrepareIpv6)
            @host.prepare_ipv6(p[:bridge], p[:routed])
            "null"
          when "remove_vlan_bridge"
            @host.remove_vlan_bridge(params(request, Protocol::Params::VlanRemove)[:vlan])
            "null"
          when "vm_features"
            @host.vm_features(params(request, Protocol::Params::Name)[:name]).to_json
          when "enable_vm_features"
            @host.enable_vm_features(params(request, Protocol::Params::Name)[:name]).to_json
          when "set_vm_limits"
            p = params(request, Protocol::Params::VmLimits)
            @host.set_vm_limits(p[:name], p[:mac], p[:limits])
            "null"
          when "vm_config"
            @host.vm_config(params(request, Protocol::Params::Name)[:name]).to_json
          when "change_vm_config"
            p = params(request, Protocol::Params::ChangeVmConfig)
            @host.change_vm_config(p[:name], p[:change]).to_json
          when "vm_limits_ready"
            "true"
          when "vm_shaping"
            @host.shaping.to_json
          when "journal" then @host.journal(params(request, Protocol::Params::Journal)[:lines]).to_json
          when "cancel_job"
            cancel(params(request, Protocol::Params::CancelJob)[:job_id]).to_json
          when "call_status"
            @call_status.call(params(request, Protocol::Params::CallStatus)[:id]).to_json
          when "replay"
            @replay.call(params(request, Protocol::Params::Replay)[:from_seq])
            "null"
          when "config_sync"
            @config_sync.call(params(request, AgentConfig))
            "null"
          when "set_panel_url"
            link = @repoint.call(params(request, Protocol::Params::PanelUrl)[:url])
            Protocol::PanelUrlResult.new(link.panel_url, link.fallback_urls).to_json
          when "self_upgrade"
            p = params(request, Protocol::Params::SelfUpgrade)
            busy = running_job_names
            raise Host::Error.new("#{busy.size} job(s) are still running on this host (#{busy.join(", ")}), try again once they finish") unless busy.empty?
            @upgrade.call(p[:version])
            "null"
          else
            raise Host::Error.new("unknown method #{request.method}")
          end
        end

        def self.result_json(value) : JSON::Any?
          return nil if value.nil?
          JSON.parse(value.to_json)
        end

        def cancel(job_id : Int64) : Bool
          reporter = @mutex.synchronize { @jobs[job_id]? }
          return false unless reporter
          reporter.cancelled = true
          reporter.log("cancel requested")
          true
        end

        def running_jobs : Int32
          @mutex.synchronize { @jobs.size }
        end

        def running_job_names : Array(String)
          @mutex.synchronize do
            @jobs.map do |job_id, reporter|
              [reporter.kind, reporter.vm_name, "job #{job_id}"].compact.join(" ")
            end
          end
        end

        private def move_step(job_id : Int64, kind : String, vm_name : String, probe : Bool, & : JobReporter -> T) : T forall T
          quiet = ->(_event : Protocol::JobEvent) { }
          return yield JobReporter.new(nil, kind, vm_name, quiet, quiet) if probe || job_id <= 0
          reporter = JobReporter.new(job_id, kind, vm_name, @live, quiet)
          @mutex.synchronize { @jobs[job_id] = reporter }
          begin
            yield reporter
          ensure
            @mutex.synchronize { @jobs.delete(job_id) if @jobs[job_id]?.same?(reporter) }
            @persist.call(Protocol::JobEvent.new("lines", job_id, ref: reporter.ref, lines: reporter.entries.to_a)) unless reporter.entries.empty?
          end
        end

        private def job(job_id : Int64, kind : String, vm_name : String?, & : JobReporter -> T) : T forall T
          reporter = JobReporter.new(job_id, kind, vm_name, @live, @persist)
          @mutex.synchronize { @jobs[job_id] = reporter }
          begin
            result = yield reporter
            reporter.finish("succeeded", result: Dispatcher.result_json(result))
            result
          rescue error : Jobs::Cancelled
            reporter.finish("cancelled")
            raise error
          rescue error
            reporter.finish("failed", error.message)
            raise error
          ensure
            @mutex.synchronize { @jobs.delete(job_id) }
          end
        end
      end
    end
  end
end
