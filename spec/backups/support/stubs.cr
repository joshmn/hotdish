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
      @after_restore.try(&.call(request))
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

    property after_restore : Proc(RestoreRequest, Nil)? = nil
    getter domains = [] of DomainInfo
    getter removed = [] of String

    def list_domains : Array(DomainInfo)
      @domains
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
      @removed << name
      @domains.reject! { |domain| domain.name == name }
    end

    getter filters = [] of {String, Array(String)}

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
      @filters << {name, addresses}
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

    property capacity_value : Capacity = Capacity.new("/var/lib/hotdish", 4000_i64 * 1024 * 1024 * 1024, 3000_i64 * 1024 * 1024 * 1024, 0_i64, 262_144_i64, 0_i64, 64, 0, 2000_i64 * 1024 * 1024 * 1024)

    def capacity : Capacity
      capacity_value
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

  AGE_RECIPIENT = "age1stubrecipient"

  @@alert_mark = 0_i64
  @@resolved_before = Set(Int64).new

  def self.mark_alerts : Nil
    @@alert_mark = Hotdish.db.reader.query_one("SELECT COALESCE(MAX(id), 0) FROM alerts", as: Int64)
    @@resolved_before = Hotdish.db.reader.query_all("SELECT id FROM alerts WHERE status = 'resolved'", as: Int64).to_set
  end

  def self.fired(rule : String) : Array(Hotdish::Monitoring::Alert)
    Hotdish.db.reader.query_all("SELECT #{Hotdish::Monitoring::Alert::COLUMNS} FROM alerts WHERE rule_key = ? AND id > ? ORDER BY id", rule, @@alert_mark) { |rs| Hotdish::Monitoring::Alert.from_rs(rs) }
  end

  def self.fired_rules : Array(String)
    Hotdish.db.reader.query_all("SELECT rule_key FROM alerts WHERE id > ? ORDER BY id", @@alert_mark, as: String)
  end

  def self.resolved : Array(Hotdish::Monitoring::Alert)
    rows = Hotdish.db.reader.query_all("SELECT #{Hotdish::Monitoring::Alert::COLUMNS} FROM alerts WHERE status = 'resolved' ORDER BY id") { |rs| Hotdish::Monitoring::Alert.from_rs(rs) }
    rows.reject { |alert| @@resolved_before.includes?(alert.id) }
  end

  def self.resolved?(rule : String, subject : String? = nil) : Bool
    resolved.any? { |alert| alert.rule_key == rule && (subject.nil? || alert.subject == subject) }
  end

  def self.pool(host_id : Int64) : Nil
    base = "192.168.#{host_id}0"
    Hotdish::VMs::IpPool.add_subnet(host_id, "#{base}.0/24", "#{base}.1", ["1.1.1.1"], [] of String, Hotdish::Audit::Actor.system)
  end

  def self.address_state(address : String) : {String, Int64?}?
    Hotdish.db.reader.query_one?("SELECT state, vm_id FROM ips WHERE address = ?", address, as: {String, Int64?})
  end

  def self.held_addresses : Array({String, String, Int64?})
    Hotdish.db.reader.query_all("SELECT address, state, vm_id FROM ips WHERE state IN ('reserved', 'used') ORDER BY address", as: {String, String, Int64?})
  end

  def self.reset : Nil
    @@alert_mark = 0_i64
    @@resolved_before.clear
    Hotdish::Hosts.clear
    pool(1_i64)
    install_age_key
  end

  def self.install_age_key : Nil
    Dir.mkdir_p(Hotdish::Paths.keys)
    File.write(Hotdish::Keys.age_identity_path, "# public key: #{AGE_RECIPIENT}\nAGE-SECRET-KEY-STUB\n")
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
    id = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES (?, 'remote')", name).last_insert_id
    pool(id)
    id
  end

  def self.custom_s3(host_id : Int64, access : String = "RACKKEY", secret : String = "racksecret", prefix : String? = "rack-prefix") : Nil
    box = Hotdish.secret_box
    Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix, host_id)
  end

  def self.wait_idle(timeout : Time::Span = 5.seconds) : Nil
    Hotdish::Jobs.wait_for_idle(timeout).should be_true
  end
end
