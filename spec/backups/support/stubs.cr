module Hotdish
  module VMs
    record VM,
      id : Int64,
      host_id : Int64,
      name : String,
      uuid : String?,
      mac : String,
      image_id : Int64,
      script_id : Int64?,
      baseline : Bool,
      protected : Bool,
      vcpus : Int32,
      ram_mb : Int64,
      disk_gb : Int64,
      desired_state : String,
      status : String,
      tailscale_ip : String?,
      tailscale_device_id : String?,
      notes : String,
      created_at : Int64,
      updated_at : Int64,
      ip_address : String?,
      username : String,
      ipv6_address : String? = nil

    module Repo
      def self.row(rs : DB::ResultSet) : VM
        id = rs.read(Int64)
        host_id = rs.read(Int64)
        name = rs.read(String)
        uuid = rs.read(String?)
        mac = rs.read(String)
        image_id = rs.read(Int64)
        script_id = rs.read(Int64?)
        baseline = rs.read(Int64) == 1
        locked = rs.read(Int64) == 1
        vcpus = rs.read(Int64).to_i32
        ram_mb = rs.read(Int64)
        disk_gb = rs.read(Int64)
        desired = rs.read(String)
        status = rs.read(String)
        created = rs.read(Int64)
        updated = rs.read(Int64)
        VM.new(id, host_id, name, uuid, mac, image_id, script_id, baseline, locked, vcpus, ram_mb, disk_gb, desired, status, nil, nil, "", created, updated, "10.0.0.#{id + 10}", "ubuntu")
      end

      COLUMNS = "id, host_id, name, uuid, mac, image_id, script_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, created_at, updated_at"

      def self.all : Array(VM)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM vms ORDER BY id") { |rs| row(rs) }
      end

      def self.find?(id : Int64) : VM?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM vms WHERE id = ?", id) { |rs| row(rs) }
      end

      def self.find_by_name?(name : String) : VM?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM vms WHERE name = ?", name) { |rs| row(rs) }
      end
    end

    class Error < Exception
    end

    class PoolEmptyError < Error
    end

    class ValidationError < Error
    end

    module Capacity
      class_property reasons : Array(String) = [] of String
      class_property calls = [] of {Int32, Int64, Int64, Int64}

      def self.check(host : Hotdish::Host, vcpus : Int32, ram_mb : Int64, disk_gb : Int64, scratch_bytes : Int64 = 0_i64) : Array(String)
        @@calls << {vcpus, ram_mb, disk_gb, scratch_bytes}
        @@reasons
      end

      def self.reset : Nil
        @@reasons = [] of String
        @@calls.clear
      end
    end

    module IpPool
      record Address, id : Int64, subnet_id : Int64, address : String, state : String, vm_id : Int64?, prefix : Int32, gateway : String, dns : Array(String), on_link : Bool = false, provider_mac : String? = nil,
        is_primary : Bool = false, vlan : Int32? = nil, family : Int32 = 4, routed : Bool = false

      class_property ipv6_blocks : Bool = false
      class_getter released = [] of Int64

      def self.ipv6_block?(host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Bool
        @@ipv6_blocks
      end

      def self.reserve_ipv6(host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : VlanMatch = VlanMatch.any, primary : Bool = false) : Address
        @@reserved << {host_id, vm_id, address}
        Address.new(900_i64 + vm_id, 2_i64, address || "2001:db8:#{host_id}::#{vm_id + 256}", "reserved", vm_id, 64, "fe80::1", ["2606:4700:4700::1111"], true, nil, primary, nil, 6, false)
      end

      def self.release(vm_id : Int64) : Nil
        @@released << vm_id
      end

      def self.mark_reserved_used(vm_id : Int64) : Nil
      end

      class_property provider_mac : String? = nil

      class_property empty : Bool = false
      class_property used = [] of Int64
      class_property next_host : Int32 = 50
      class_getter reserved = [] of {Int64, Int64, String?}

      def self.reserve(host_id : Int64, vm_id : Int64, address : String? = nil) : Address
        @@reserved << {host_id, vm_id, address}
        raise PoolEmptyError.new("no free addresses") if @@empty
        raise ValidationError.new("#{address} is not in any subnet on this host") if address && !address.starts_with?("192.168.#{host_id}0.")
        @@next_host += 1
        Address.new(@@next_host.to_i64, 1_i64, address || "192.168.#{host_id}0.#{@@next_host}", "reserved", vm_id, 24, "192.168.#{host_id}0.1", ["1.1.1.1"], false, @@provider_mac)
      end

      def self.mark_used(address_id : Int64) : Nil
        @@used << address_id
      end

      def self.reset : Nil
        @@empty = false
        @@used.clear
        @@reserved.clear
        @@next_host = 50
        @@provider_mac = nil
        @@ipv6_blocks = false
        @@released.clear
      end
    end

    module Images
      record Image, id : Int64, default_username : String

      def self.find?(id : Int64) : Image?
        Image.new(id, "ubuntu")
      end

      def self.username_for(image : Image) : String
        image.default_username
      end
    end
  end

  module Keys
    class Error < Exception
    end

    class_property identity_path : String = __FILE__

    def self.age_identity_path : String
      @@identity_path
    end

    def self.age_recipient : String
      "age1stubrecipient"
    end

    def self.age_identity : String
      "AGE-SECRET-KEY-STUB"
    end

    def self.recovery_kit(passphrase : String) : Bytes
      "kit:#{passphrase}".to_slice
    end
  end

  module VMs
    module Reconciler
      def self.reconcile_host(host_id : Int64) : Nil
      end
    end
  end

  module Tailscale
    class_property key : String? = nil

    def self.auth_key_for(vm_name : String) : String?
      @@key
    end
  end

  module Monitoring
    module Rollup
      def self.write_hour(hour_start : Int64) : Nil
      end
    end

    module Alerts
      record Call, kind : String, rule : String, subject : String, message : String

      class_getter calls = [] of Call

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
        @@calls << Call.new("fire", rule_key, subject, message)
      end

      class_property raise_on_resolve : Bool = false

      def self.resolve(rule_key : String, subject : String) : Nil
        raise "alerts are down" if @@raise_on_resolve
        @@calls << Call.new("resolve", rule_key, subject, "")
      end

      def self.fired(rule : String) : Array(Call)
        @@calls.select { |call| call.kind == "fire" && call.rule == rule }
      end

      def self.reset : Nil
        @@calls.clear
        @@raise_on_resolve = false
      end
    end
  end
end

module BackupSpecSupport
  class StubHost < Hotdish::Host
    property online : Bool = true
    getter backups = [] of BackupRequest
    getter restores = [] of RestoreRequest
    property backup_error : Exception? = nil
    property restore_error : Exception? = nil
    property urls_ready : Bool = true
    property disks_ready : Bool = true

    def data_disks_ready? : Bool
      @disks_ready
    end

    getter urls_checks = 0
    property backup_delay : Time::Span = 0.seconds
    property execs = [] of Array(String)
    getter written = [] of {String, String, Int32}
    getter cancelled_jobs = [] of String

    def online? : Bool
      @online
    end

    property chains : Bool = false
    property results = [] of Proc(BackupRequest, BackupResult)

    def backup_chains? : Bool
      @chains
    end

    def backup(request : BackupRequest, reporter : Hotdish::Jobs::Reporter) : BackupResult
      @backups << request
      sleep @backup_delay if @backup_delay > 0.seconds
      reporter.check_cancelled!
      if error = @backup_error
        raise error
      end
      if maker = @results.shift?
        return maker.call(request)
      end
      BackupResult.new(request.object_prefix, 1000_i64, "ab" * 32, 1500_i64, %({"vm_name":"#{request.vm_name}"}))
    end

    getter vlans = [] of {String, Int32}

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      @vlans << {bridge, vlan}
      "hdbr#{vlan}"
    end

    def restores_from_urls? : Bool
      @urls_checks += 1
      @urls_ready
    end

    def restore(request : RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
      @restores << request
      reporter.check_cancelled!
      if error = @restore_error
        raise error
      end
    end

    def domain(name : String) : DomainInfo?
      DomainInfo.new(name, "uuid-#{name}", DomainState::Running, 2, 2_097_152_i64, 2_097_152_i64, true, true)
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : ExecResult
      @execs << argv
      ExecResult.new(0, "", "")
    end

    def list_domains : Array(DomainInfo)
      [] of DomainInfo
    end

    def provision(spec : ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
      ""
    end

    def power(name : String, action : PowerAction) : Nil
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
    end

    def remove_domain(name : String) : Nil
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
    end

    def adopt_info(name : String) : DomainInfo
      domain(name).not_nil!
    end

    def agent_ping(name : String) : Bool
      true
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      @written << {path, content, mode}
    end

    def guest_interfaces(name : String) : Array(GuestInterface)
      [] of GuestInterface
    end

    def host_stats : HostStats
      raise "unused"
    end

    def domain_stats : Array(DomainStats)
      [] of DomainStats
    end

    def capacity : Capacity
      raise "unused"
    end

    def cancel_domain_job(name : String) : Nil
      @cancelled_jobs << name
    end

    def refresh_image(image : ImageSpec, source_url : String, checksum_url : String, reporter : Hotdish::Jobs::Reporter) : String
      ""
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      ""
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      {"", 0_i64}
    end

    def open_serial(name : String) : IO
      IO::Memory.new
    end

    def open_vnc(name : String) : IO
      IO::Memory.new
    end

    def pending_updates : PendingUpdates
      PendingUpdates.new(0, 0, false, [] of String)
    end

    def apt_upgrade(reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def reboot_host : Nil
    end

    def smart : Array(SmartReport)
      [] of SmartReport
    end

    def hardening : Array(HardeningCheck)
      [] of HardeningCheck
    end

    def journal(lines : Int32 = 500) : String
      ""
    end
  end

  def self.reset : Nil
    Hotdish::VMs::Capacity.reset
    Hotdish::VMs::IpPool.reset
    Hotdish::Monitoring::Alerts.reset
    Hotdish::Tailscale.key = nil
    Hotdish::Hosts.clear
    Hotdish::Backups::Gate.reset
    Hotdish::Keys.identity_path = __FILE__
  end

  def self.configure_s3(endpoint : String = "http://127.0.0.1:9", bucket : String = "bkt") : Nil
    Hotdish::Settings.set("s3.bucket", bucket)
    Hotdish::Settings.set("s3.endpoint", endpoint)
    Hotdish::Settings.set("s3.path_style", "true")
    Hotdish::Settings.set("s3.prefix", "hotdish")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
  end

  def self.add_vm(name : String = "web01", host_id : Int64 = 1_i64, status : String = "ready", locked : Bool = false, created_at : Int64 = 1_000_000_i64) : Int64
    Hotdish.db.writer.exec(<<-SQL, host_id, name, "52:54:00:00:00:#{Random::Secure.hex(1)}:#{Random::Secure.hex(1)}", locked ? 1 : 0, status, created_at).last_insert_id
      INSERT INTO vms (host_id, name, mac, image_id, baseline, protected, vcpus, ram_mb, disk_gb, status, created_at)
      VALUES (?, ?, ?, 1, 1, ?, 2, 2048, 20, ?, ?)
      SQL
  end

  def self.add_host(name : String = "rack") : Int64
    Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES (?, 'remote')", name).last_insert_id
  end

  def self.custom_s3(host_id : Int64, access : String = "RACKKEY", secret : String = "racksecret", prefix : String? = "rack-prefix") : Nil
    box = Hotdish.secret_box
    Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix, host_id)
  end

  def self.wait_idle(timeout : Time::Span = 5.seconds) : Nil
    Hotdish::Jobs.wait_for_idle(timeout).should be_true
  end
end
