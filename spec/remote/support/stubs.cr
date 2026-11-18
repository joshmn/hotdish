module Hotdish
  module Monitoring
    record StubVmState, up : Bool
    record StubAgentState, responsive : Bool

    class StubStore
      def vm_state(host_id : Int64, name : String) : StubVmState?
        nil
      end

      def agent_state(host_id : Int64, name : String) : StubAgentState?
        nil
      end

      def tailscale(name : String) : Bool?
        nil
      end
    end

    def self.store : StubStore
      StubStore.new
    end

    def self.latest_host(host_id : Int64) : Hotdish::HostTypes::HostStats?
      nil
    end

    def self.latest_vm(name : String) : Hotdish::HostTypes::DomainStats?
      nil
    end

    def self.temperature_metrics(host_id : Int64) : Array(String)
      [] of String
    end

    module Alerts
      record Call, op : String, rule_key : String, subject : String, message : String, host_id : Int64?

      @@calls = [] of Call

      def self.calls : Array(Call)
        @@calls
      end

      def self.reset! : Nil
        @@calls.clear
      end

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
        @@calls << Call.new("fire", rule_key, subject, message, host_id)
      end

      def self.resolve(rule_key : String, subject : String, host_id : Int64? = nil) : Nil
        @@calls << Call.new("resolve", rule_key, subject, "", host_id)
      end
    end

    module Rollup
      @@hours = [] of Int64

      def self.hours : Array(Int64)
        @@hours
      end

      def self.write_hour(hour_start : Int64) : Int32
        @@hours << hour_start
        0
      end
    end
  end

  module VMs
    module Reconciler
      @@hosts = [] of Int64

      def self.hosts : Array(Int64)
        @@hosts
      end

      def self.reconcile_host(host_id : Int64) : Nil
        @@hosts << host_id
      end
    end
  end
end

module SpecSupport
  class TestHost < Hotdish::Host
    getter calls = [] of String
    property reachable : Bool = true
    property serial_io : IO? = nil
    property wait_for_cancel : Bool = false
    property provision_gate : Channel(Nil)? = nil
    getter iso_chunks = [] of {String, Int64, Bytes}

    def iso_folder(folder : String) : Hotdish::HostTypes::IsoFolder
      calls << "iso_folder #{folder}"
      Hotdish::HostTypes::IsoFolder.new(folder, [Hotdish::HostTypes::IsoFile.new("debian.iso", 700_i64, 1_i64)], 10_i64, 20_i64)
    end

    def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      iso_chunks << {upload_id, offset, data}
      offset + data.size
    end

    def download_iso(request : Hotdish::HostTypes::IsoDownload, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::IsoAdded
      calls << "download_iso #{request.url}"
      reporter.log("downloading #{request.name}")
      Hotdish::HostTypes::IsoAdded.new(request.name, 700_i64, "cd" * 32)
    end

    def online? : Bool
      reachable
    end

    def list_domains : Array(Hotdish::HostTypes::DomainInfo)
      calls << "list_domains"
      [Hotdish::HostTypes::DomainInfo.new("web01", "uuid-1", Hotdish::HostTypes::DomainState::Running, 2, 2097152_i64, 2097152_i64, true, true, ["52:54:00:00:00:01"])]
    end

    def domain(name : String) : Hotdish::HostTypes::DomainInfo?
      list_domains.find { |info| info.name == name }
    end

    def provision(spec : Hotdish::HostTypes::ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
      calls << "provision"
      reporter.log("starting #{spec.name}")
      reporter.progress("create", 50.0)
      provision_gate.try(&.receive)
      reporter.log("done")
      "uuid-#{spec.name}"
    end

    def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
      calls << "power #{name} #{action}"
      raise Hotdish::Host::NotFound.new("no such domain #{name}") if name == "ghost"
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
    end

    def remove_domain(name : String) : Nil
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
    end

    property firewall_known : Bool = true
    getter firewall_calls = [] of {String, String, Array(String), Array(Hotdish::HostTypes::FirewallRule)?}

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(Hotdish::HostTypes::FirewallRule)?) : Nil
      raise Hotdish::Host::Error.new("unknown method set_firewall") unless firewall_known
      raise Hotdish::Host::Error.new("local can't enforce firewalls yet because bridge filtering is off") if name == "nofilter"
      firewall_calls << {name, mac, addresses, rules}
    end

    def list_snapshots(name : String) : Array(Hotdish::HostTypes::SnapshotInfo)
      calls << "list_snapshots #{name}"
      raise Hotdish::Host::NotFound.new("no such domain #{name}") if name == "ghost"
      [Hotdish::HostTypes::SnapshotInfo.new("hd-20261201T120000Z", "before upgrade", 1796126400_i64, "running", 4096_i64)]
    end

    def create_snapshot(name : String, snapshot : String, description : String) : Hotdish::HostTypes::SnapshotInfo
      calls << "create_snapshot #{name} #{snapshot} #{description}"
      Hotdish::HostTypes::SnapshotInfo.new(snapshot, description, 1796126400_i64, "running", 0_i64)
    end

    def revert_snapshot(name : String, snapshot : String, reporter : Hotdish::Jobs::Reporter) : Nil
      calls << "revert_snapshot #{name} #{snapshot}"
      reporter.log("rolling back #{name}")
    end

    def delete_snapshot(name : String, snapshot : String, reporter : Hotdish::Jobs::Reporter) : Nil
      calls << "delete_snapshot #{name} #{snapshot}"
      reporter.log("merging #{snapshot}")
    end

    def delete_all_snapshots(name : String, reporter : Hotdish::Jobs::Reporter) : Nil
      calls << "delete_all_snapshots #{name}"
    end

    def ensure_private_network(key : String) : Nil
      calls << "ensure_private_network #{key}"
    end

    property rescue_error : String? = nil

    def rescue_enter(name : String, spec : Hotdish::HostTypes::RescueSpec, reporter : Hotdish::Jobs::Reporter) : String
      calls << "rescue_enter #{name} #{spec.username} #{spec.image.name}"
      if message = rescue_error
        raise Hotdish::Host::Error.new(message)
      end
      reporter.log("the rescue system is up")
      "<domain><name>#{name}</name></domain>"
    end

    def rescue_boot(name : String, spec : Hotdish::HostTypes::RescueSpec, reporter : Hotdish::Jobs::Reporter) : Nil
      calls << "rescue_boot #{name}"
    end

    def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Hotdish::Jobs::Reporter) : Nil
      calls << "rescue_leave #{name} #{domain_xml ? "with" : "without"} #{start}"
    end

    property disk_error : String? = nil

    def add_data_disk(name : String, disk : Hotdish::HostTypes::DataDisk) : Hotdish::HostTypes::DiskAttach
      calls << "add_data_disk #{name} #{disk.name} #{disk.size_gb}"
      if message = disk_error
        raise Hotdish::Host::Error.new(message)
      end
      Hotdish::HostTypes::DiskAttach.new("vdb", true)
    end

    def grow_data_disk(name : String, disk : Hotdish::HostTypes::DataDisk) : Bool
      calls << "grow_data_disk #{name} #{disk.name} #{disk.size_gb}"
      false
    end

    def remove_data_disk(name : String, disk : Hotdish::HostTypes::DataDisk) : Nil
      calls << "remove_data_disk #{name} #{disk.name}"
    end

    def data_disks_ready? : Bool
      disk_error.nil?
    end

    property vlan_error : String? = nil

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      calls << "ensure_vlan_bridge #{bridge} #{vlan}"
      if message = vlan_error
        raise Hotdish::Host::Error.new(message)
      end
      "hdbr#{vlan}"
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      calls << "remove_vlan_bridge #{vlan}"
      if message = vlan_error
        raise Hotdish::Host::Error.new(message)
      end
    end

    def remove_private_network(key : String) : Nil
      calls << "remove_private_network #{key}"
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      calls << "attach_private_nic #{name} #{key} #{mac}"
    end

    def detach_private_nic(name : String, mac : String) : Nil
      calls << "detach_private_nic #{name} #{mac}"
    end

    def adopt_info(name : String) : Hotdish::HostTypes::DomainInfo
      list_domains.first
    end

    def agent_ping(name : String) : Bool
      true
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : Hotdish::HostTypes::ExecResult
      calls << "exec #{argv.join(" ")}"
      Hotdish::HostTypes::ExecResult.new(0, "ran #{argv.join(" ")}", "")
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
    end

    def guest_interfaces(name : String) : Array(Hotdish::HostTypes::GuestInterface)
      [] of Hotdish::HostTypes::GuestInterface
    end

    def host_stats : Hotdish::HostTypes::HostStats
      Hotdish::HostTypes::HostStats.new(Time.utc.to_unix, 12.5, 4, 8_000_000_i64, 4_000_000_i64, 0.5, 0.4, 0.3, 1000_i64, [] of Hotdish::HostTypes::DiskUsage, 10_i64, 20_i64, [] of Hotdish::HostTypes::NetRate, [] of Hotdish::HostTypes::Temperature, [] of Hotdish::HostTypes::RaidArray, true)
    end

    def domain_stats : Array(Hotdish::HostTypes::DomainStats)
      [] of Hotdish::HostTypes::DomainStats
    end

    def capacity : Hotdish::HostTypes::Capacity
      Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 100_i64, 50_i64, 40_i64, 8192_i64, 2048_i64, 4, 2, 10_i64)
    end

    def backup(request : Hotdish::HostTypes::BackupRequest, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::BackupResult
      reporter.log("backing up")
      if wait_for_cancel
        60.times do
          break if reporter.cancelled?
          sleep 50.milliseconds
        end
      end
      raise Hotdish::Jobs::Cancelled.new if reporter.cancelled?
      Hotdish::HostTypes::BackupResult.new(request.object_prefix, 10_i64, "abc", 5_i64, "{}")
    end

    getter restores = [] of Hotdish::HostTypes::RestoreRequest

    def restore(request : Hotdish::HostTypes::RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
      @restores << request
    end

    def cancel_domain_job(name : String) : Nil
    end

    def refresh_image(image : Hotdish::HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Hotdish::Jobs::Reporter) : String
      "/images/#{image.name}"
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      "console of #{name}"
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      {"more", offset + 4}
    end

    def open_serial(name : String) : IO
      serial_io || raise Hotdish::Host::Error.new("no serial")
    end

    def open_vnc(name : String) : IO
      raise Hotdish::Host::Error.new("no vnc")
    end

    def pending_updates : Hotdish::HostTypes::PendingUpdates
      Hotdish::HostTypes::PendingUpdates.new(0, 0, false, [] of String)
    end

    def apt_upgrade(reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def reboot_host : Nil
    end

    def smart : Array(Hotdish::HostTypes::SmartReport)
      [] of Hotdish::HostTypes::SmartReport
    end

    def hardening : Array(Hotdish::HostTypes::HardeningCheck)
      [] of Hotdish::HostTypes::HardeningCheck
    end

    def journal(lines : Int32 = 500) : String
      "journal #{lines}"
    end
  end

  class RecordingNotifier < Hotdish::Remote::Agent::Notifier
    getter sent = [] of {String, String, String}
    getter rules = [] of String

    def deliver(config : Hotdish::Remote::AgentConfig, title : String, body : String, status : String, rule : String = "panel_unreachable") : Int32
      @rules << rule
      @sent << {title, body, status}
      1
    end
  end
end

class Hotdish::LocalHost < SpecSupport::TestHost
end

class SpecSupport::DuplexIO < IO
  def initialize(@input : IO, @output : IO)
  end

  def read(slice : Bytes) : Int32
    @input.read(slice)
  end

  def write(slice : Bytes) : Nil
    @output.write(slice)
    @output.flush
  end

  def close : Nil
    @input.close rescue nil
    @output.close rescue nil
    super
  end
end
