require "base64"
require "../host"
require "./remote"
require "./protocol"
require "./transport"
require "./stream_broker"
require "./shell_stream"
require "../settings"
require "../realtime/root_shell"

module Hotdish
  module Remote
    class RemoteHost < Host
      class Dropped
      end

      class CallLost < Exception
      end

      class OutdatedAgent < Host::Error
      end

      alias Outcome = Protocol::Response | Protocol::ErrorFrame | Dropped

      STATS_FRESH = 10

      def self.stats_fresh : Int64
        {STATS_FRESH.to_i64, Checkins.sample_seconds.to_i64 * 2}.max
      end

      class_property await_poll : Time::Span = 30.seconds

      getter agent_version : String = ""
      getter latest_at : Int64 = 0_i64
      property clock : Proc(Int64) = -> { Remote.now }
      property given_up : Proc(Bool) = -> { false }
      getter? forgotten : Bool = false

      @transport : Transport? = nil
      @pending = {} of String => Channel(Outcome)
      @reporters = {} of Int64 => Jobs::Reporter
      @mutex = Mutex.new
      @latest_host : HostTypes::HostStats? = nil
      @latest_domains = [] of HostTypes::DomainStats
      @local_job_ids = Atomic(Int64).new(0_i64)

      def attach(transport : Transport, version : String = "") : Nil
        previous = nil
        @mutex.synchronize do
          previous = @transport
          @transport = transport
          @agent_version = version unless version.empty?
        end
        previous.try { |old| old.close unless old.same?(transport) }
        fail_pending
      end

      def detach(transport : Transport) : Nil
        changed = false
        @mutex.synchronize do
          if @transport.same?(transport)
            @transport = nil
            changed = true
          end
        end
        fail_pending if changed
      end

      def disconnect : Nil
        @forgotten = true
        transport = @mutex.synchronize { @transport.tap { @transport = nil } }
        transport.try(&.close)
        fail_pending
      end

      def online? : Bool
        @mutex.synchronize { @transport.try { |transport| !transport.closed? } || false }
      end

      def complete(frame : Protocol::Response | Protocol::ErrorFrame) : Nil
        id = frame.id
        return unless id
        waiter = @mutex.synchronize { @pending[id]? }
        return unless waiter
        select
        when waiter.send(frame)
        else
        end
      end

      private def fail_pending : Nil
        waiters = @mutex.synchronize { @pending.values }
        waiters.each do |waiter|
          select
          when waiter.send(Dropped.new)
          else
          end
        end
      end

      def update_live(sample : Protocol::MetricLive) : Nil
        @mutex.synchronize do
          @latest_host = sample.host
          @latest_domains = sample.domains
          @latest_at = @clock.call
        end
      end

      def apply_job_event(event : Protocol::JobEvent) : Bool
        job_id = event.job_id || return false
        reporter = @mutex.synchronize { @reporters[job_id]? }
        return false unless reporter
        case event.op
        when "log"
          event.line.try { |line| reporter.relay(job_line(event, line)) }
        when "progress"
          event.progress.try { |progress| reporter.progress(progress) }
        end
        true
      end

      def job_line(event : Protocol::JobEvent, line : String) : Jobs::Line
        Jobs::Line.new(line, event.at_ms || Jobs::Line.now_ms, id, name, event.ref.try(&.[0, 64]), event.ref ? event.seq : nil)
      end

      def reporter?(job_id : Int64) : Bool
        @mutex.synchronize { @reporters.has_key?(job_id) }
      end

      private def abandoned? : Bool
        forgotten? || given_up.call
      end

      def request(method : String, params : JSON::Any, timeout : Time::Span = Protocol.timeout(method), id : String = Random::Secure.hex(8)) : JSON::Any
        raise AgentUnavailable.new("#{name} was removed from the panel") if forgotten?
        raise AgentUnavailable.new("#{name} isn't connected") unless online?
        frame = Protocol::Request.new(id, method, params).to_json
        waiter = Channel(Outcome).new(1)
        @mutex.synchronize { @pending[id] = waiter }
        deadline = Time.instant + timeout
        sent = false
        begin
          loop do
            remaining = deadline - Time.instant
            raise AgentUnavailable.new("#{name} didn't answer #{method} before it timed out") if remaining <= Time::Span.zero
            raise AgentUnavailable.new("giving up on #{method}, #{name} was removed or has been offline too long") if abandoned?
            unless sent
              transport = @mutex.synchronize { @transport }
              unless transport
                wait_for_reconnect(deadline, method)
                next
              end
              begin
                transport.send(frame)
                sent = true
              rescue Transport::Closed
                wait_for_reconnect(deadline, method)
                next
              end
            end
            select
            when outcome = waiter.receive
              case outcome
              when Protocol::Response
                return outcome.result
              when Protocol::ErrorFrame
                raise translate(outcome)
              else
                sent = false
                wait_for_reconnect(deadline, method)
              end
            when timeout({remaining, 1.second}.min)
            end
          end
        ensure
          @mutex.synchronize { @pending.delete(id) }
        end
      end

      private def wait_for_reconnect(deadline : Time::Instant, method : String) : Nil
        until online?
          raise AgentUnavailable.new("#{name} disconnected during #{method}") if Time.instant >= deadline || abandoned?
          sleep 100.milliseconds
        end
      end

      private def translate(frame : Protocol::ErrorFrame) : Exception
        case frame.code
        when "not_found"         then NotFound.new(frame.message)
        when "agent_unavailable" then AgentUnavailable.new(frame.message)
        when "cancelled"         then Jobs::Cancelled.new
        else                          Error.new(frame.message)
        end
      end

      def call(method : String, params, type : T.class, timeout : Time::Span = Protocol.timeout(method), id : String = Random::Secure.hex(8)) : T forall T
        result = request(method, JSON.parse(params.to_json), timeout, id)
        {% if T == Nil %}
          nil
        {% else %}
          T.from_json(result.to_json)
        {% end %}
      rescue error : JSON::SerializableError | JSON::ParseException
        raise Error.new("#{name} sent back a #{method} result the panel can't read: #{error.message}")
      end

      private def job_call(reporter : Jobs::Reporter, method : String, type : T.class, & : Int64 -> _) : T forall T
        with_job(reporter) do |job_id|
          params = yield job_id
          id = Random::Secure.hex(8)
          Jobs.remember_call(job_id, id, method) if reporter.is_a?(Jobs::DatabaseReporter)
          call(method, params, type, id: id)
        end
      end

      def call_state(id : String) : Protocol::CallState
        call("call_status", Protocol::Params::CallStatus.new(id: id), Protocol::CallState)
      rescue error : Host::Error
        raise CallLost.new("#{@name} runs an older agent that can't report on work it started before the panel restarted") if old_agent?(error)
        raise error
      end

      def resume_call(id : String, method : String, reporter : Jobs::Reporter, timeout : Time::Span = Protocol.timeout(method)) : JSON::Any
        with_job(reporter) { |_job_id| await_call(id, method, timeout) }
      end

      def await_call(id : String, method : String, timeout : Time::Span = Protocol.timeout(method)) : JSON::Any
        waiter = Channel(Outcome).new(1)
        @mutex.synchronize { @pending[id] = waiter }
        deadline = Time.instant + timeout
        begin
          loop do
            raise Error.new("#{@name} took too long to finish #{method}") if Time.instant > deadline
            raise AgentUnavailable.new("giving up on #{method}, #{@name} was removed or has been offline too long") if abandoned?
            wait_for_reconnect(deadline, method)
            state = call_state(id)
            case state.state
            when "done"
              return settle_stored(state.response, method)
            when "running"
              select
              when outcome = waiter.receive
                case outcome
                when Protocol::Response
                  return outcome.result
                when Protocol::ErrorFrame
                  raise settle_error(outcome, method)
                end
              when timeout({deadline - Time.instant, RemoteHost.await_poll}.min.clamp(Time::Span.zero, RemoteHost.await_poll))
              end
            else
              raise CallLost.new("#{@name} has no record of the #{method} it was running, so it probably restarted too")
            end
          end
        ensure
          @mutex.synchronize { @pending.delete(id) }
        end
      end

      private def settle_stored(text : String?, method : String) : JSON::Any
        frame = begin
          text.try { |raw| Protocol.parse(raw) }
        rescue ProtocolError
          nil
        end
        case frame
        when Protocol::Response   then frame.result
        when Protocol::ErrorFrame then raise settle_error(frame, method)
        else                           raise CallLost.new("#{@name} stored an answer for #{method} that the panel can't read")
        end
      end

      private def settle_error(frame : Protocol::ErrorFrame, method : String) : Exception
        return CallLost.new("#{@name} restarted during #{method}, so the work stopped partway") if frame.code == Protocol::AGENT_RESTARTED
        translate(frame)
      end

      private def with_job(reporter : Jobs::Reporter, & : Int64 -> T) : T forall T
        job_id = reporter.is_a?(Jobs::DatabaseReporter) ? reporter.job_id : @local_job_ids.sub(1) - 1
        @mutex.synchronize { @reporters[job_id] = reporter }
        stop = Channel(Nil).new
        spawn(name: "remote-cancel-#{job_id}") { watch_cancel(job_id, reporter, stop) }
        begin
          yield job_id
        ensure
          stop.close
          @mutex.synchronize { @reporters.delete(job_id) }
        end
      end

      private def watch_cancel(job_id : Int64, reporter : Jobs::Reporter, stop : Channel(Nil)) : Nil
        loop do
          select
          when stop.receive?
            return
          when timeout(1.second)
          end
          next unless reporter.cancelled?
          begin
            call("cancel_job", Protocol::Params::CancelJob.new(job_id: job_id), Nil)
          rescue Error
          end
          return
        end
      end

      def list_domains : Array(DomainInfo)
        call("list_domains", nil, Array(DomainInfo))
      end

      def domain(name : String) : DomainInfo?
        call("domain", Protocol::Params::Name.new(name: name), DomainInfo?)
      end

      def provision(spec : ProvisionSpec, reporter : Jobs::Reporter) : String
        raise OutdatedAgent.new(passwords_too_old) if spec.password_hash.presence && !sets_vm_passwords?
        job_call(reporter, "provision", String) { |job_id| Protocol::Params::Provision.new(job_id: job_id, spec: spec) }
      end

      def power(name : String, action : PowerAction) : Nil
        call("power", Protocol::Params::Power.new(name: name, action: action), Nil)
      end

      def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
        call("set_resources", Protocol::Params::SetResources.new(name: name, vcpus: vcpus, ram_mb: ram_mb), Nil)
      end

      def grow_disk(name : String, disk_gb : Int64) : Nil
        call("grow_disk", Protocol::Params::GrowDisk.new(name: name, disk_gb: disk_gb), Nil)
      end

      def remove_domain(name : String) : Nil
        call("remove_domain", Protocol::Params::Name.new(name: name), Nil)
      end

      def remove_domain_keeping_data_disks(name : String) : Nil
        raise Host::Error.new(keep_data_disks_refusal) unless keeps_data_disks?
        call("remove_domain_keep", Protocol::Params::Name.new(name: name), Nil)
      end

      def list_snapshots(name : String) : Array(SnapshotInfo)
        call("list_snapshots", Protocol::Params::Name.new(name: name), Array(SnapshotInfo))
      end

      def create_snapshot(name : String, snapshot : String, description : String) : SnapshotInfo
        call("create_snapshot", Protocol::Params::CreateSnapshot.new(name: name, snapshot: snapshot, description: description), SnapshotInfo)
      end

      def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
        job_call(reporter, "revert_snapshot", Nil) { |job_id| Protocol::Params::SnapshotJob.new(job_id: job_id, name: name, snapshot: snapshot) }
      end

      def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
        job_call(reporter, "delete_snapshot", Nil) { |job_id| Protocol::Params::SnapshotJob.new(job_id: job_id, name: name, snapshot: snapshot) }
      end

      def delete_all_snapshots(name : String, reporter : Jobs::Reporter) : Nil
        job_call(reporter, "delete_all_snapshots", Nil) { |job_id| Protocol::Params::SnapshotsJob.new(job_id: job_id, name: name) }
      end

      def rescue_enter(name : String, spec : RescueSpec, reporter : Jobs::Reporter) : String
        job_call(reporter, "rescue_enter", String) { |job_id| Protocol::Params::Rescue.new(job_id: job_id, name: name, spec: spec) }
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_rescue : error.message)
      end

      def rescue_boot(name : String, spec : RescueSpec, reporter : Jobs::Reporter) : Nil
        job_call(reporter, "rescue_boot", Nil) { |job_id| Protocol::Params::Rescue.new(job_id: job_id, name: name, spec: spec) }
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_rescue : error.message)
      end

      def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Jobs::Reporter) : Nil
        job_call(reporter, "rescue_leave", Nil) { |job_id| Protocol::Params::RescueLeave.new(job_id: job_id, name: name, domain_xml: domain_xml, start: start) }
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_rescue : error.message)
      end

      def add_data_disk(name : String, disk : DataDisk) : DiskAttach
        call("add_data_disk", Protocol::Params::DataDiskCall.new(name: name, disk: disk), DiskAttach)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_disks : error.message)
      end

      def grow_data_disk(name : String, disk : DataDisk) : Bool
        call("grow_data_disk", Protocol::Params::DataDiskCall.new(name: name, disk: disk), Bool)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_disks : error.message)
      end

      def remove_data_disk(name : String, disk : DataDisk) : Nil
        call("remove_data_disk", Protocol::Params::DataDiskCall.new(name: name, disk: disk), Nil)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? too_old_for_disks : error.message)
      end

      def data_disks_ready? : Bool
        call("data_disks_ready", nil, Bool)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        false
      end

      def too_old_for_disks : String
        "update #{@name} first, its agent is too old for extra disks"
      end

      def too_old_for_rescue : String
        "update #{@name} first, its agent is too old for rescue mode"
      end

      def ensure_private_network(key : String) : Nil
        call("ensure_private_network", Protocol::Params::PrivateNetwork.new(key: key), Nil)
      end

      def remove_private_network(key : String) : Nil
        call("remove_private_network", Protocol::Params::PrivateNetwork.new(key: key), Nil)
      end

      def attach_private_nic(name : String, key : String, mac : String) : Nil
        call("attach_private_nic", Protocol::Params::AttachNic.new(name: name, key: key, mac: mac), Nil)
      end

      def detach_private_nic(name : String, mac : String) : Nil
        call("detach_private_nic", Protocol::Params::DetachNic.new(name: name, mac: mac), Nil)
      end

      def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
        call("set_ip_filter", Protocol::Params::SetIpFilter.new(name: name, mac: mac, addresses: addresses), Nil)
      end

      def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(FirewallRule)?) : Nil
        call("set_firewall", Protocol::Params::SetFirewall.new(name: name, mac: mac, addresses: addresses, rules: rules), Nil)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to apply firewalls" : error.message)
      end

      def adopt_info(name : String) : DomainInfo
        call("adopt_info", Protocol::Params::Name.new(name: name), DomainInfo)
      end

      def import_survey(names : Array(String)) : ImportSurvey
        raise Host::Error.new(import_refusal) unless supports?("import")
        call("import_survey", Protocol::Params::ImportSurvey.new(names: names), ImportSurvey)
      end

      def import_domain(spec : ImportSpec, reporter : Jobs::Reporter) : String
        raise Host::Error.new(import_refusal) unless supports?("import")
        job_call(reporter, "import_domain", String) { |job_id| Protocol::Params::ImportDomain.new(job_id: job_id, spec: spec) }
      end

      def import_revert(name : String, xml : String) : Nil
        raise Host::Error.new(import_refusal) unless supports?("import")
        call("import_revert", Protocol::Params::ImportRevert.new(name: name, xml: xml), Nil)
      end

      def agent_ping(name : String) : Bool
        call("agent_ping", Protocol::Params::Name.new(name: name), Bool)
      end

      def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : ExecResult
        params = Protocol::Params::Exec.new(name: name, argv: argv, input: input, timeout_seconds: timeout.total_seconds)
        call("exec", params, ExecResult, timeout + 15.seconds)
      end

      def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
        call("write_file", Protocol::Params::WriteFile.new(name: name, path: path, content: content, mode: mode), Nil)
      end

      def guest_interfaces(name : String) : Array(GuestInterface)
        call("guest_interfaces", Protocol::Params::Name.new(name: name), Array(GuestInterface))
      end

      def guest_filesystems(name : String) : Array(GuestFilesystem)?
        return unless supports?("disk_usage")
        call("guest_filesystems", Protocol::Params::Name.new(name: name), Array(GuestFilesystem)?)
      end

      def vm_disk_usage : Array(VmDiskUsage)
        return [] of VmDiskUsage unless supports?("disk_usage")
        call("vm_disk_usage", nil, Array(VmDiskUsage))
      end

      def host_stats : HostStats
        fresh = @mutex.synchronize { @latest_host if @clock.call - @latest_at <= RemoteHost.stats_fresh }
        fresh || call("host_stats", nil, HostStats)
      end

      def domain_stats : Array(DomainStats)
        fresh = @mutex.synchronize { @latest_domains if @latest_host && @clock.call - @latest_at <= RemoteHost.stats_fresh }
        fresh || call("domain_stats", nil, Array(DomainStats))
      end

      def capacity : Capacity
        call("capacity", nil, Capacity)
      end

      def hardware : Hardware?
        call("hardware", nil, Hardware)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        nil
      end

      def backup(request : BackupRequest, reporter : Jobs::Reporter) : BackupResult
        job_call(reporter, "backup", BackupResult) { |job_id| Protocol::Params::Backup.new(job_id: job_id, request: request) }
      end

      def restore(request : RestoreRequest, reporter : Jobs::Reporter) : Nil
        method = request.incremental? ? "restore_chain" : (request.urls ? "restore_urls" : "restore")
        job_call(reporter, method, Nil) { |job_id| Protocol::Params::Restore.new(job_id: job_id, request: request) }
      rescue error : Host::Error
        raise error unless old_agent?(error)
        raise Host::Error.new(too_old_for_chains) if method == "restore_chain"
        raise Host::Error.new(too_old_for_urls) if method == "restore_urls"
        raise error
      end

      def backup_chains? : Bool
        call("backup_chains_ready", nil, Bool)
      rescue Host::Error
        false
      end

      def too_old_for_chains : String
        "update #{@name} first, its agent is too old to restore a backup that builds on earlier backups"
      end

      def restores_from_urls? : Bool
        call("restore_urls_ready", nil, Bool)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        false
      end

      def move_info : MoveInfo
        call("move_info", nil, MoveInfo)
      rescue error : Host::Error
        raise move_error(error)
      end

      def move_source(name : String) : MoveSource
        call("move_source", Protocol::Params::Name.new(name: name), MoveSource)
      rescue error : Host::Error
        raise move_error(error)
      end

      def move_receive(request : MoveReceive, reporter : Jobs::Reporter) : MoveTransfer
        if request.probe?
          call("move_receive", Protocol::Params::MoveReceive.new(job_id: 0_i64, request: request), MoveTransfer, request.wait_seconds.seconds + 30.seconds)
        else
          job_call(reporter, "move_receive", MoveTransfer) { |job_id| Protocol::Params::MoveReceive.new(job_id: job_id, request: request) }
        end
      rescue error : Host::Error
        raise move_error(error)
      end

      def move_send(request : MoveSend, reporter : Jobs::Reporter) : MoveTransfer
        if request.probe?
          call("move_send", Protocol::Params::MoveSend.new(job_id: 0_i64, request: request), MoveTransfer, (request.connect_seconds + request.probe_seconds).seconds + 60.seconds)
        else
          job_call(reporter, "move_send", MoveTransfer) { |job_id| Protocol::Params::MoveSend.new(job_id: job_id, request: request) }
        end
      rescue error : Host::Error
        raise move_error(error)
      end

      def move_place(request : MovePlace) : String
        call("move_place", Protocol::Params::MovePlace.new(request: request), String)
      rescue error : Host::Error
        raise move_error(error)
      end

      def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
        call("move_discard", Protocol::Params::MoveDiscard.new(name: name, domain: domain, files: files), Nil)
      rescue error : Host::Error
        raise move_error(error)
      end

      private def move_error(error : Host::Error) : Host::Error
        old_agent?(error) ? OutdatedAgent.new(move_too_old) : error
      end

      def sets_vm_passwords? : Bool
        call("vm_passwords_ready", nil, Bool)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        false
      end

      def set_user_password(name : String, user : String, password_hash : String?) : Nil
        call("set_user_password", Protocol::Params::SetUserPassword.new(name: name, user: user, password_hash: password_hash), Nil)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        raise OutdatedAgent.new(passwords_too_old)
      end

      @features : Set(String)? = nil
      @features_version = ""

      def supports?(feature : String) : Bool
        known = @mutex.synchronize { @features_version == @agent_version ? @features : nil }
        unless known
          list = begin
            call("features", nil, Array(String))
          rescue error : Host::Error
            raise error unless old_agent?(error)
            [] of String
          end
          known = list.to_set
          @mutex.synchronize do
            @features = known
            @features_version = @agent_version
          end
        end
        known.includes?(feature)
      end

      def too_old_for_urls : String
        "update #{@name} first, its agent is too old to restore a backup from another host"
      end

      def iso_folder(folder : String) : IsoFolder
        isos!
        call("iso_folder", Protocol::Params::IsoFolder.new(folder: folder), IsoFolder)
      end

      def prepare_iso_folder(folder : String) : String
        isos!
        call("prepare_iso_folder", Protocol::Params::IsoFolder.new(folder: folder), String)
      end

      def download_iso(request : IsoDownload, reporter : Jobs::Reporter) : IsoAdded
        isos!
        job_call(reporter, "download_iso", IsoAdded) { |job_id| Protocol::Params::DownloadIso.new(job_id: job_id, request: request) }
      end

      def start_iso_upload(upload : IsoUpload) : Int64
        isos!
        call("start_iso_upload", Protocol::Params::IsoUploadStart.new(upload: upload), Int64)
      end

      def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
        call("iso_upload_chunk", Protocol::Params::IsoUploadChunk.new(upload_id: upload_id, offset: offset, data: Base64.strict_encode(data)), Int64)
      end

      def finish_iso_upload(upload : IsoUpload, sha256 : String?) : IsoAdded
        call("finish_iso_upload", Protocol::Params::IsoUploadFinish.new(upload: upload, sha256: sha256), IsoAdded)
      end

      def abort_iso_upload(upload_id : String) : Nil
        call("abort_iso_upload", Protocol::Params::IsoUploadAbort.new(upload_id: upload_id), Nil)
      end

      def delete_iso(folder : String, name : String) : Nil
        isos!
        call("delete_iso", Protocol::Params::DeleteIso.new(folder: folder, name: name), Nil)
      end

      def provision_iso(spec : IsoInstallSpec, reporter : Jobs::Reporter) : String
        isos!
        job_call(reporter, "provision_iso", String) { |job_id| Protocol::Params::ProvisionIso.new(job_id: job_id, spec: spec) }
      end

      def eject_iso(name : String) : Array(String)
        isos!
        call("eject_iso", Protocol::Params::Name.new(name: name), Array(String))
      end

      private def isos! : Nil
        raise Host::Error.new(iso_refusal) unless supports?("isos")
      end

      def cancel_domain_job(name : String) : Nil
        call("cancel_domain_job", Protocol::Params::Name.new(name: name), Nil)
      end

      def refresh_image(image : ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
        job_call(reporter, "refresh_image", String) { |job_id| Protocol::Params::RefreshImage.new(job_id: job_id, image: image, source_url: source_url, checksum_url: checksum_url) }
      end

      def list_images : Array(ImageFile)
        images!
        call("list_images", nil, Array(ImageFile))
      end

      def fetch_image(image : ImageSpec, reporter : Jobs::Reporter) : ImageFile
        images!
        job_call(reporter, "fetch_image", ImageFile) { |job_id| Protocol::Params::FetchImage.new(job_id: job_id, image: image) }
      end

      def delete_image(file : String) : Nil
        images!
        call("delete_image", Protocol::Params::DeleteImage.new(file: file), Nil)
      end

      private def images! : Nil
        raise Host::Error.new(images_refusal) unless supports?("images")
      end

      def console_log(name : String, bytes : Int32 = 65536) : String
        call("console_log", Protocol::Params::ConsoleLog.new(name: name, bytes: bytes), String)
      end

      def console_read(name : String, offset : Int64) : {String, Int64}
        call("console_read", Protocol::Params::ConsoleRead.new(name: name, offset: offset), Tuple(String, Int64))
      end

      def open_serial(name : String) : IO
        open_stream("serial", name)
      end

      def open_vnc(name : String) : IO
        open_stream("vnc", name)
      end

      def open_root_shell(cols : Int32, rows : Int32) : Realtime::Backend
        io = open_stream(Realtime::RootShell::KIND, "", cols, rows)
        stream = io.as?(WebSocketIO) || raise Host::Error.new("#{@name} answered the shell request with a stream the panel can't use")
        stream.idle_timeout = {Settings.int("terminal.idle_minutes").minutes + 1.minute, WebSocketIO::IDLE_TIMEOUT}.max
        ShellStream.new(stream)
      rescue error : Host::Error | Remote::Error
        raise Host::Error.new(old_stream?(error) ? "update #{@name} first, its agent is too old to open a shell on the host" : error.message)
      end

      private def old_stream?(error : Exception) : Bool
        message = error.message.to_s
        message.includes?("unknown stream kind") || message.includes?("unknown method")
      end

      def open_stream(kind : String, vm : String, cols : Int32? = nil, rows : Int32? = nil) : IO
        token, entry = StreamBroker.expect(id)
        begin
          call("stream_open", Protocol::Params::StreamOpen.new(kind: kind, vm: vm, token: token, cols: cols, rows: rows), Nil)
          select
          when io = entry.channel.receive
            io
          when timeout(Protocol.timeout("stream_open"))
            raise Error.new("#{self.name} never connected back to the panel for the #{kind} stream")
          end
        rescue error
          StreamBroker.cancel(token)
          entry.abandon
          raise error
        end
      end

      def pending_updates : PendingUpdates
        call("pending_updates", nil, PendingUpdates)
      end

      def apt_upgrade(reporter : Jobs::Reporter) : Nil
        job_call(reporter, "apt_upgrade", Nil) { |job_id| Protocol::Params::AptUpgrade.new(job_id: job_id) }
      end

      def reboot_host : Nil
        call("reboot_host", nil, Nil)
      end

      def smart : Array(SmartReport)
        call("smart", nil, Array(SmartReport))
      end

      def harden(action : String) : String
        call("harden", Protocol::Params::Harden.new(action: action), String)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to harden the host from the panel" : error.message)
      end

      @hardening_choices = false

      def harden_apply(choices : HostHardening::Choices) : String
        call("harden_with", Protocol::Params::HardenWith.new(action: "apply", choices: choices), String)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        @hardening_choices = false
        return harden("apply") if choices.factory?
        raise Host::Error.new(HostHardening::Choices.update_message(@name))
      end

      def hardening(choices : HostHardening::Choices) : Array(HardeningCheck)
        checks = call("hardening_with", Protocol::Params::HardeningWith.new(choices: choices), Array(HardeningCheck))
        @hardening_choices = true
        checks
      rescue error : Host::Error
        raise error unless old_agent?(error)
        @hardening_choices = false
        hardening
      end

      def hardening_choices? : Bool
        @hardening_choices
      end

      def tailscale_ssh : String
        call("tailscale_ssh", nil, String)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to manage Tailscale SSH" : error.message)
      end

      def set_tailscale_ssh(on : Bool) : String
        call("set_tailscale_ssh", Protocol::Params::TailscaleSsh.new(on: on), String)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to manage Tailscale SSH" : error.message)
      end

      def vm_firewalls : String
        return super unless supports?("vm_firewall_switch")
        call("vm_firewalls", nil, String)
      end

      def set_vm_firewalls(on : Bool) : String
        return super unless supports?("vm_firewall_switch")
        call("set_vm_firewalls", Protocol::Params::TailscaleSsh.new(on: on), String)
      end

      def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
        call("ensure_vlan_bridge", Protocol::Params::VlanBridge.new(bridge: bridge, vlan: vlan), String)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to put VMs on a VLAN" : error.message)
      end

      def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
        call("prepare_ipv6", Protocol::Params::PrepareIpv6.new(bridge: bridge, routed: routed), Nil)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? ipv6_update_message : error.message)
      end

      def ipv6? : Bool
        call("prepare_ipv6", Protocol::Params::PrepareIpv6.new(bridge: "", routed: [] of String), Nil)
        true
      rescue error : Host::Error
        raise error unless old_agent?(error)
        false
      end

      def remove_vlan_bridge(vlan : Int32) : Nil
        call("remove_vlan_bridge", Protocol::Params::VlanRemove.new(vlan: vlan), Nil)
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to remove VLANs" : error.message)
      end

      def vm_features(name : String) : VmFeatures
        call("vm_features", Protocol::Params::Name.new(name: name), VmFeatures, 15.seconds)
      rescue error : Host::Error
        raise OutdatedAgent.new(too_old_for_vm_setup) if old_agent?(error)
        raise error
      end

      def enable_vm_features(name : String) : VmFeatures
        call("enable_vm_features", Protocol::Params::Name.new(name: name), VmFeatures)
      rescue error : Host::Error
        raise OutdatedAgent.new(too_old_for_vm_setup) if old_agent?(error)
        raise error
      end

      def set_vm_limits(name : String, mac : String, limits : VmLimits) : Nil
        call("set_vm_limits", Protocol::Params::VmLimits.new(name: name, mac: mac, limits: limits), Nil)
      rescue error : Host::Error
        raise OutdatedAgent.new(too_old_for_limits) if old_agent?(error)
        raise error
      end

      def vm_config(name : String) : VmConfig
        call("vm_config", Protocol::Params::Name.new(name: name), VmConfig, 15.seconds)
      rescue error : Host::Error
        raise OutdatedAgent.new(too_old_for_vm_config) if old_agent?(error)
        raise error
      end

      def change_vm_config(name : String, change : VmConfigChange) : VmConfig
        call("change_vm_config", Protocol::Params::ChangeVmConfig.new(name: name, change: change), VmConfig)
      rescue error : Host::Error
        raise OutdatedAgent.new(too_old_for_vm_config) if old_agent?(error)
        raise error
      end

      def too_old_for_vm_config : String
        "update #{@name} first, its agent is too old to change a VM's CPU model, watchdog or whether it starts with the host"
      end

      def sets_vm_limits? : Bool
        call("vm_limits_ready", nil, Bool, 15.seconds)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        false
      end

      def shaping : HostTypes::Shaping
        call("vm_shaping", nil, HostTypes::Shaping, 15.seconds)
      rescue error : Host::Error
        raise error unless old_agent?(error)
        HostTypes::Shaping.new
      end

      def too_old_for_limits : String
        "update #{@name} first, its agent is too old to set speed limits"
      end

      def too_old_for_vm_setup : String
        "update #{@name} first, its agent is too old to change how VMs are set up"
      end

      private def old_agent?(error : Exception) : Bool
        error.message.to_s.includes?("unknown method")
      end

      def hardening : Array(HardeningCheck)
        call("hardening", nil, Array(HardeningCheck))
      rescue error : Host::Error
        raise Host::Error.new(old_agent?(error) ? "update #{@name} first, its agent is too old to run the security checks" : error.message)
      end

      def journal(lines : Int32 = 500) : String
        call("journal", Protocol::Params::Journal.new(lines: lines), String)
      end

      def self_upgrade(version : String) : Nil
        call("self_upgrade", Protocol::Params::SelfUpgrade.new(version: version), Nil)
      end

      def config_sync(config : JSON::Serializable) : Nil
        call("config_sync", config, Nil)
      end

      def takes_panel? : Bool
        supports?("panel_move")
      end

      def start_panel_bundle(upload_id : String, size_bytes : Int64) : Int64
        raise OutdatedAgent.new(panel_move_refusal) unless takes_panel?
        call("start_panel_bundle", Protocol::Params::PanelBundleStart.new(upload_id: upload_id, size_bytes: size_bytes), Int64)
      end

      def panel_bundle_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
        call("panel_bundle_chunk", Protocol::Params::PanelBundleChunk.new(upload_id: upload_id, offset: offset, data: Base64.strict_encode(data)), Int64)
      end

      def install_panel(upload_id : String, sha256 : String, passphrase : String, agent_port : Int32) : PanelInstalled
        call("install_panel", Protocol::Params::PanelInstall.new(upload_id: upload_id, sha256: sha256, passphrase: passphrase, agent_port: agent_port), PanelInstalled)
      end

      def abort_panel_bundle(upload_id : String) : Nil
        call("abort_panel_bundle", Protocol::Params::PanelBundleAbort.new(upload_id: upload_id), Nil)
      end

      def remove_panel : Nil
        call("remove_panel", nil, Nil)
      end

      def set_panel_url(url : String) : Protocol::PanelUrlResult
        call("set_panel_url", Protocol::Params::PanelUrl.new(url: url), Protocol::PanelUrlResult)
      rescue error : Host::Error
        raise OutdatedAgent.new("update #{@name} first, its agent is too old to be told where the panel moved") if old_agent?(error)
        raise error
      end
    end
  end
end
