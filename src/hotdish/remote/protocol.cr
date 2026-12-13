require "./remote"
require "../host_hardening/choices"

module Hotdish
  module Remote
    module Protocol
      record Hello,
        version : String,
        host_id : Int64,
        host_name : String,
        last_acked_seq : Int64,
        arch : String = "amd64",
        pending_events : Int64 = 0_i64,
        epoch : String = "",
        checkins : Bool = false,
        protocol : Int32 = PROTOCOL_VERSION,
        build : String = "",
        type : String = "hello" do
        include JSON::Serializable
      end

      record Request,
        id : String,
        method : String,
        params : JSON::Any = JSON::Any.new(nil),
        type : String = "req" do
        include JSON::Serializable
      end

      record Response,
        id : String,
        result : JSON::Any = JSON::Any.new(nil),
        type : String = "res" do
        include JSON::Serializable
      end

      record ErrorFrame,
        code : String,
        message : String,
        id : String? = nil,
        type : String = "error" do
        include JSON::Serializable
      end

      record Event,
        seq : Int64,
        kind : String,
        payload : JSON::Any,
        id : String = "",
        type : String = "event" do
        include JSON::Serializable

        def live? : Bool
          seq == 0
        end
      end

      record Ack, seq : Int64, type : String = "ack" do
        include JSON::Serializable
      end

      record Ping, ts : Int64 = Remote.now, type : String = "ping" do
        include JSON::Serializable
      end

      record Pong, ts : Int64 = Remote.now, type : String = "pong" do
        include JSON::Serializable
      end

      alias Frame = Hello | Request | Response | ErrorFrame | Event | Ack | Ping | Pong

      KINDS = %w(job alert audit metric recording)

      def self.parse(text : String) : Frame
        raw = JSON.parse(text).as_h?
        raise ProtocolError.new("the frame isn't a JSON object") unless raw
        case raw["type"]?.try(&.as_s?)
        when "hello" then Hello.from_json(text)
        when "req"   then Request.from_json(text)
        when "res"   then Response.from_json(text)
        when "error" then ErrorFrame.from_json(text)
        when "event" then Event.from_json(text)
        when "ack"   then Ack.from_json(text)
        when "ping"  then Ping.from_json(text)
        when "pong"  then Pong.from_json(text)
        else              raise ProtocolError.new("the frame has an unknown type")
        end
      rescue error : JSON::ParseException | JSON::SerializableError
        raise ProtocolError.new("couldn't parse the frame: #{error.message}")
      end

      def self.event(seq : Int64, kind : String, payload) : Event
        Event.new(seq, kind, JSON.parse(payload.to_json), "ev-#{seq}")
      end

      def self.request(method : String, params = nil, id : String = Random::Secure.hex(8)) : Request
        Request.new(id, method, JSON.parse(params.to_json))
      end

      UNSTORED = Set{
        "list_domains", "domain", "agent_ping", "guest_interfaces", "host_stats", "domain_stats",
        "capacity", "console_log", "console_read", "pending_updates", "smart", "hardening",
        "journal", "adopt_info", "cancel_job", "replay", "config_sync", "stream_open", "renew",
        "list_snapshots", "tailscale_ssh", "set_tailscale_ssh", "harden", "call_status", "hardening_with", "harden_with", "set_panel_url", "restore_urls_ready", "prepare_ipv6",
        "move_info", "move_source",
        "vm_passwords_ready", "backup_chains_ready", "data_disks_ready",
        "vm_features", "vm_limits_ready", "vm_shaping", "vm_config",
        "features", "iso_folder", "iso_upload_chunk", "list_images", "import_survey",
        "guest_filesystems", "vm_disk_usage", "vm_firewalls",
        "start_panel_bundle", "panel_bundle_chunk", "install_panel", "abort_panel_bundle", "remove_panel",
      }

      AGENT_FEATURES = %w(os_profiles isos move_disks reinstall_keeps_disks iso_ipv6 images import disk_usage vm_firewall_switch network_extras panel_move backup_stream)

      AGENT_RESTARTED = "agent_restarted"
      UPGRADE_BUSY    = "an update is already in progress on this host"

      LONG = Set{"provision", "download_iso", "provision_iso", "backup", "restore", "restore_urls", "restore_chain", "refresh_image", "fetch_image", "apt_upgrade", "revert_snapshot", "delete_snapshot", "delete_all_snapshots", "move_receive", "move_send", "rescue_enter", "rescue_boot", "rescue_leave", "import_domain"}

      TIMEOUTS = {
        "provision"            => 4.hours,
        "import_domain"        => 48.hours,
        "import_survey"        => 5.minutes,
        "import_revert"        => 5.minutes,
        "backup"               => 24.hours,
        "restore"              => 24.hours,
        "restore_urls"         => 24.hours,
        "move_info"            => 30.seconds,
        "move_source"          => 2.minutes,
        "move_receive"         => 48.hours,
        "move_send"            => 48.hours,
        "move_place"           => 30.minutes,
        "move_discard"         => 5.minutes,
        "restore_chain"        => 24.hours,
        "refresh_image"        => 2.hours,
        "fetch_image"          => 2.hours,
        "list_images"          => 1.minute,
        "delete_image"         => 5.minutes,
        "apt_upgrade"          => 2.hours,
        "exec"                 => 10.minutes,
        "write_file"           => 2.minutes,
        "power"                => 3.minutes,
        "remove_domain"        => 5.minutes,
        "remove_domain_keep"   => 5.minutes,
        "grow_disk"            => 10.minutes,
        "list_snapshots"       => 1.minute,
        "create_snapshot"      => 10.minutes,
        "revert_snapshot"      => 2.hours,
        "delete_snapshot"      => 8.hours,
        "delete_all_snapshots" => 24.hours,
        "rescue_enter"         => 2.hours,
        "rescue_boot"          => 2.hours,
        "rescue_leave"         => 30.minutes,
        "add_data_disk"        => 3.minutes,
        "grow_data_disk"       => 10.minutes,
        "remove_data_disk"     => 3.minutes,
        "set_resources"        => 2.minutes,
        "journal"              => 1.minute,
        "smart"                => 1.minute,
        "hardening"            => 1.minute,
        "tailscale_ssh"        => 1.minute,
        "harden"               => 12.minutes,
        "harden_with"          => 12.minutes,
        "hardening_with"       => 1.minute,
        "set_tailscale_ssh"    => 1.minute,
        "vm_firewalls"         => 1.minute,
        "set_vm_firewalls"     => 1.minute,
        "ensure_vlan_bridge"   => 4.minutes,
        "remove_vlan_bridge"   => 4.minutes,
        "prepare_ipv6"         => 2.minutes,
        "set_firewall"         => 1.minute,
        "set_user_password"    => 1.minute,
        "vm_features"          => 1.minute,
        "enable_vm_features"   => 2.minutes,
        "set_vm_limits"        => 1.minute,
        "vm_config"            => 1.minute,
        "change_vm_config"     => 2.minutes,
        "pending_updates"      => 1.minute,
        "replay"               => 30.minutes,
        "self_upgrade"         => 10.minutes,
        "host_stats"           => 15.seconds,
        "domain_stats"         => 15.seconds,
        "agent_ping"           => 20.seconds,
        "guest_filesystems"    => 20.seconds,
        "vm_disk_usage"        => 1.minute,
        "stream_open"          => 20.seconds,
        "cancel_job"           => 10.seconds,
        "config_sync"          => 30.seconds,
        "download_iso"         => 12.hours,
        "provision_iso"        => 30.minutes,
        "prepare_iso_folder"   => 2.minutes,
        "start_iso_upload"     => 2.minutes,
        "iso_upload_chunk"     => 2.minutes,
        "finish_iso_upload"    => 45.minutes,
        "delete_iso"           => 5.minutes,
        "eject_iso"            => 1.minute,
        "start_panel_bundle"   => 1.minute,
        "panel_bundle_chunk"   => 2.minutes,
        "install_panel"        => 10.minutes,
        "abort_panel_bundle"   => 1.minute,
        "remove_panel"         => 3.minutes,
      }

      DEFAULT_TIMEOUT = 30.seconds

      def self.timeout(method : String) : Time::Span
        TIMEOUTS[method]? || DEFAULT_TIMEOUT
      end

      def self.long?(method : String) : Bool
        LONG.includes?(method)
      end

      def self.idempotent_store?(method : String) : Bool
        !UNSTORED.includes?(method)
      end

      module Params
        alias Name = NamedTuple(name: String)
        alias Provision = NamedTuple(job_id: Int64, spec: HostTypes::ProvisionSpec)
        alias ImportDomain = NamedTuple(job_id: Int64, spec: HostTypes::ImportSpec)
        alias ImportSurvey = NamedTuple(names: Array(String))
        alias ImportRevert = NamedTuple(name: String, xml: String)
        alias Power = NamedTuple(name: String, action: HostTypes::PowerAction)
        alias SetResources = NamedTuple(name: String, vcpus: Int32?, ram_mb: Int64?)
        alias GrowDisk = NamedTuple(name: String, disk_gb: Int64)
        alias SetIpFilter = NamedTuple(name: String, mac: String, addresses: Array(String))
        alias SetFirewall = NamedTuple(name: String, mac: String, addresses: Array(String), rules: Array(HostTypes::FirewallRule)?)
        alias Exec = NamedTuple(name: String, argv: Array(String), input: String?, timeout_seconds: Float64)
        alias WriteFile = NamedTuple(name: String, path: String, content: String, mode: Int32)
        alias Backup = NamedTuple(job_id: Int64, request: HostTypes::BackupRequest)
        alias Restore = NamedTuple(job_id: Int64, request: HostTypes::RestoreRequest)
        alias RefreshImage = NamedTuple(job_id: Int64, image: HostTypes::ImageSpec, source_url: String, checksum_url: String)
        alias FetchImage = NamedTuple(job_id: Int64, image: HostTypes::ImageSpec)
        alias DeleteImage = NamedTuple(file: String)
        alias ConsoleLog = NamedTuple(name: String, bytes: Int32)
        alias ConsoleRead = NamedTuple(name: String, offset: Int64)
        alias StreamOpen = NamedTuple(kind: String, vm: String, token: String, cols: Int32?, rows: Int32?)
        alias AptUpgrade = NamedTuple(job_id: Int64)
        alias CancelJob = NamedTuple(job_id: Int64)
        alias Journal = NamedTuple(lines: Int32)
        alias TailscaleSsh = NamedTuple(on: Bool)
        alias Harden = NamedTuple(action: String)
        alias HardenWith = NamedTuple(action: String, choices: HostHardening::Choices)
        alias HardeningWith = NamedTuple(choices: HostHardening::Choices)
        alias VlanBridge = NamedTuple(bridge: String, vlan: Int32)
        alias VlanRemove = NamedTuple(vlan: Int32)
        alias PrepareIpv6 = NamedTuple(bridge: String, routed: Array(String))
        alias Replay = NamedTuple(from_seq: Int64)
        alias SelfUpgrade = NamedTuple(version: String)
        alias Renew = NamedTuple(csr: String)
        alias PrivateNetwork = NamedTuple(key: String)
        alias AttachNic = NamedTuple(name: String, key: String, mac: String)
        alias DetachNic = NamedTuple(name: String, mac: String)
        alias CreateSnapshot = NamedTuple(name: String, snapshot: String, description: String)
        alias SnapshotJob = NamedTuple(job_id: Int64, name: String, snapshot: String)
        alias SnapshotsJob = NamedTuple(job_id: Int64, name: String)
        alias CallStatus = NamedTuple(id: String)
        alias PanelUrl = NamedTuple(url: String)
        alias MoveReceive = NamedTuple(job_id: Int64, request: HostTypes::MoveReceive)
        alias MoveSend = NamedTuple(job_id: Int64, request: HostTypes::MoveSend)
        alias MovePlace = NamedTuple(request: HostTypes::MovePlace)
        alias MoveDiscard = NamedTuple(name: String, domain: Bool, files: Array(String)?)
        alias SetUserPassword = NamedTuple(name: String, user: String, password_hash: String?)
        alias VmLimits = NamedTuple(name: String, mac: String, limits: HostTypes::VmLimits)
        alias ChangeVmConfig = NamedTuple(name: String, change: HostTypes::VmConfigChange)
        alias Rescue = NamedTuple(job_id: Int64, name: String, spec: HostTypes::RescueSpec)
        alias RescueLeave = NamedTuple(job_id: Int64, name: String, domain_xml: String?, start: Bool)
        alias DataDiskCall = NamedTuple(name: String, disk: HostTypes::DataDisk)
        alias IsoFolder = NamedTuple(folder: String)
        alias DownloadIso = NamedTuple(job_id: Int64, request: HostTypes::IsoDownload)
        alias IsoUploadStart = NamedTuple(upload: HostTypes::IsoUpload)
        alias IsoUploadChunk = NamedTuple(upload_id: String, offset: Int64, data: String)
        alias IsoUploadFinish = NamedTuple(upload: HostTypes::IsoUpload, sha256: String?)
        alias IsoUploadAbort = NamedTuple(upload_id: String)
        alias PanelBundleStart = NamedTuple(upload_id: String, size_bytes: Int64)
        alias PanelBundleChunk = NamedTuple(upload_id: String, offset: Int64, data: String)
        alias PanelInstall = NamedTuple(upload_id: String, sha256: String, passphrase: String, agent_port: Int32)
        alias PanelBundleAbort = NamedTuple(upload_id: String)
        alias DeleteIso = NamedTuple(folder: String, name: String)
        alias ProvisionIso = NamedTuple(job_id: Int64, spec: HostTypes::IsoInstallSpec)
      end

      record CallState, state : String, response : String? = nil do
        include JSON::Serializable
      end

      record PanelUrlResult, url : String, fallbacks : Array(String) do
        include JSON::Serializable
      end

      record JobEvent,
        op : String,
        job_id : Int64? = nil,
        line : String? = nil,
        progress : Jobs::Progress? = nil,
        status : String? = nil,
        error : String? = nil,
        log : String? = nil,
        kind : String? = nil,
        vm_name : String? = nil,
        ref : String? = nil,
        result : JSON::Any? = nil,
        started_at : Int64? = nil,
        finished_at : Int64? = nil,
        seq : Int64? = nil,
        at_ms : Int64? = nil,
        lines : Array(LogLine)? = nil do
        include JSON::Serializable
      end

      record LogLine, seq : Int64, at_ms : Int64, line : String do
        include JSON::Serializable
      end

      record AlertEvent, op : String, rule_key : String, subject : String, message : String = "" do
        include JSON::Serializable
      end

      record AuditEvent, action : String, actor : String, target : String? = nil, details : Hash(String, String) = {} of String => String, result : String = "ok", ts : Int64 = Remote.now do
        include JSON::Serializable
      end

      record MetricLive, host : HostTypes::HostStats?, domains : Array(HostTypes::DomainStats), ts : Int64, shape : String = "live" do
        include JSON::Serializable
      end

      record MetricValue, avg : Float64, max : Float64 do
        include JSON::Serializable
      end

      record MetricMinute,
        ts : Int64,
        series : Hash(String, Hash(String, MetricValue)),
        shape : String = "minute" do
        include JSON::Serializable
      end
    end
  end
end
