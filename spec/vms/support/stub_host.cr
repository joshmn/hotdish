module VMSpec
  class StubHost < Hotdish::Host
    getter domains = {} of String => DomainInfo
    getter calls = [] of String
    getter provisioned = [] of ProvisionSpec
    getter written = {} of String => {String, Int32}
    getter execs = [] of Array(String)
    getter filters = [] of {String, String, Array(String)}
    getter resources = [] of {String, Int32?, Int64?}
    getter grown = [] of {String, Int64}
    getter removed = [] of String
    property interfaces = {} of String => Array(GuestInterface)
    property capacity_value : Capacity
    property agent_alive = true
    property provision_error : String? = nil
    property exec_handler : Proc(Array(String), ExecResult)? = nil
    property shutdown_works = true
    property is_online = true
    property apply_switches_address : String? = nil
    property exec_timeout_on_netplan = true
    getter vlans = [] of {String, Int32}
    property vlan_error : String? = nil
    getter removed_vlans = [] of Int32
    property vlan_remove_error : String? = nil
    getter private_networks = Set(String).new
    property features = Set{"os_profiles", "isos"}

    def supports?(feature : String) : Bool
      @features.includes?(feature)
    end

    getter private_nics = [] of {String, String, String}
    getter iso_files = {} of String => Int64
    getter iso_folders = [] of String
    getter iso_downloads = [] of IsoDownload
    getter iso_uploads = {} of String => {IsoUpload, IO::Memory}
    getter iso_installs = [] of IsoInstallSpec
    getter ejected = [] of String
    getter deleted_isos = [] of String
    property iso_error : String? = nil

    def iso_folder(folder : String) : IsoFolder
      raise Hotdish::Host::Error.new(iso_refusal) unless supports?("isos")
      IsoFolder.new(folder, @iso_files.map { |name, size| IsoFile.new(name, size, 0_i64) }, 100_i64 * 1024 * 1024 * 1024, 200_i64 * 1024 * 1024 * 1024)
    end

    def prepare_iso_folder(folder : String) : String
      if message = @iso_error
        raise Hotdish::Host::Error.new(message)
      end
      @iso_folders << folder
      folder
    end

    def download_iso(request : IsoDownload, reporter : Hotdish::Jobs::Reporter) : IsoAdded
      @iso_downloads << request
      if message = @iso_error
        raise Hotdish::Host::Error.new(message)
      end
      @iso_files[request.name] = 1234_i64
      IsoAdded.new(request.name, 1234_i64, "ab" * 32)
    end

    def start_iso_upload(upload : IsoUpload) : Int64
      existing = @iso_uploads[upload.upload_id]?
      return existing[1].size.to_i64 if existing
      @iso_uploads[upload.upload_id] = {upload, IO::Memory.new}
      0_i64
    end

    def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      entry = @iso_uploads[upload_id]? || raise Hotdish::Host::Error.new("upload #{upload_id} isn't open on this server, start it again")
      buffer = entry[1]
      raise Hotdish::Host::Error.new("this server has #{buffer.size} bytes of the upload, so the next chunk has to start there, not at #{offset}") unless offset == buffer.size
      buffer.write(data)
      buffer.size.to_i64
    end

    def finish_iso_upload(upload : IsoUpload, sha256 : String?) : IsoAdded
      entry = @iso_uploads.delete(upload.upload_id) || raise Hotdish::Host::Error.new("upload isn't open")
      data = entry[1].to_slice
      raise Hotdish::Host::Error.new("this server only has #{data.size} of #{upload.size_bytes} bytes, so the upload isn't done") unless data.size == upload.size_bytes
      actual = Digest::SHA256.hexdigest(data)
      raise Hotdish::Host::Error.new("the sha256 of the uploaded file is #{actual}, not #{sha256}, so it was thrown away") if sha256 && sha256 != actual
      @iso_files[upload.name] = data.size.to_i64
      IsoAdded.new(upload.name, data.size.to_i64, actual)
    end

    def abort_iso_upload(upload_id : String) : Nil
      @iso_uploads.delete(upload_id)
    end

    def delete_iso(folder : String, name : String) : Nil
      @deleted_isos << name
      @iso_files.delete(name)
    end

    def provision_iso(spec : IsoInstallSpec, reporter : Hotdish::Jobs::Reporter) : String
      @calls << "provision_iso #{spec.name}"
      if message = @provision_error
        raise Hotdish::Host::Error.new(message)
      end
      @iso_installs << spec
      add_domain(spec.name, macs: [spec.network.mac])
      "uuid-#{spec.name}"
    end

    def eject_iso(name : String) : Array(String)
      @ejected << name
      ["/var/lib/hotdish/isos/#{@iso_installs.find { |spec| spec.name == name }.try(&.iso) || "x.iso"}"]
    end

    property ipv6_ok = true
    getter routed = [] of {String, Array(String)}

    def ipv6? : Bool
      @ipv6_ok
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      raise Hotdish::Host::Error.new(ipv6_update_message) unless @ipv6_ok
      @calls << "prepare_ipv6 #{bridge} #{routed.join(",")}"
      @routed << {bridge, routed}
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      @calls << "ensure_vlan_bridge #{bridge} #{vlan}"
      if message = @vlan_error
        raise Hotdish::Host::Error.new(message)
      end
      @vlans << {bridge, vlan}
      "hdbr#{vlan}"
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      @calls << "remove_vlan_bridge #{vlan}"
      if message = @vlan_remove_error
        raise Hotdish::Host::Error.new(message)
      end
      @removed_vlans << vlan
    end

    def ensure_private_network(key : String) : Nil
      @private_networks << key
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      @private_nics << {name, key, mac}
    end

    def detach_private_nic(name : String, mac : String) : Nil
      @private_nics.reject! { |nic| nic[0] == name && nic[2] == mac }
    end

    def initialize(id : Int64 = 1_i64, name : String = "local", total_mb : Int64 = 32768_i64, allocated_mb : Int64 = 0_i64, cpus : Int32 = 8, disk_total : Int64 = 2000_i64 * 1024 * 1024 * 1024, disk_free : Int64 = 1500_i64 * 1024 * 1024 * 1024)
      super(id, name)
      @arch = "amd64"
      @capacity_value = Capacity.new("/var/lib/hotdish/host", disk_total, disk_free, 0_i64, total_mb, allocated_mb, cpus, 0, 100_i64 * 1024 * 1024 * 1024)
    end

    def online? : Bool
      @is_online
    end

    def add_domain(name : String, state : DomainState = DomainState::Running, uuid : String = "uuid-#{name}", macs : Array(String) = [] of String) : Nil
      @domains[name] = DomainInfo.new(name, uuid, state, 2, 2_097_152_i64, 2_097_152_i64, true, true, macs)
    end

    def list_domains : Array(DomainInfo)
      @domains.values
    end

    def domain(name : String) : DomainInfo?
      @domains[name]?
    end

    def provision(spec : ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
      @calls << "provision #{spec.name}"
      @provisioned << spec
      reporter.log("stub provisioning #{spec.name}")
      if message = @provision_error
        raise Hotdish::Host::Error.new(message)
      end
      uuid = "uuid-#{spec.name}"
      add_domain(spec.name, DomainState::Running, uuid, [spec.network.mac])
      @interfaces[spec.name] = [
        GuestInterface.new("lo", nil, ["127.0.0.1"]),
        GuestInterface.new("eth0", spec.network.mac, spec.network.addresses),
        GuestInterface.new("tailscale0", nil, ["100.101.102.103/32"]),
      ]
      uuid
    end

    def power(name : String, action : PowerAction) : Nil
      @calls << "power #{name} #{action.to_s.downcase}"
      raise Hotdish::Host::NotFound.new("no domain #{name}") unless @domains.has_key?(name)
      current = @domains[name]
      state = case action
              when PowerAction::Start    then DomainState::Running
              when PowerAction::ForceOff then DomainState::ShutOff
              when PowerAction::Shutdown then @shutdown_works ? DomainState::ShutOff : current.state
              else                            current.state
              end
      @domains[name] = DomainInfo.new(name, current.uuid, state, current.vcpus, current.max_memory_kb, current.memory_kb, current.autostart, current.persistent, current.macs)
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
      @calls << "set_resources #{name}"
      @resources << {name, vcpus, ram_mb}
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
      @calls << "grow_disk #{name} #{disk_gb}"
      @grown << {name, disk_gb}
    end

    def remove_domain(name : String) : Nil
      @calls << "remove_domain #{name}"
      @removed << name
      @domains.delete(name)
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
      @calls << "set_ip_filter #{name} #{addresses.join(",")}"
      @filters << {name, mac, addresses}
    end

    getter firewalls = [] of {String, String, Array(String), Array(FirewallRule)?}
    property firewall_error : String? = nil

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(FirewallRule)?) : Nil
      @calls << "set_firewall #{name}"
      if message = @firewall_error
        raise Hotdish::Host::Error.new(message)
      end
      @firewalls << {name, mac, addresses, rules}
    end

    def adopt_info(name : String) : DomainInfo
      @domains[name]? || raise Hotdish::Host::NotFound.new("no domain #{name}")
    end

    property import_looks = {} of String => ImportLook
    property import_notes = [] of String
    getter imported = [] of ImportSpec
    property import_error : String? = nil
    property after_import : Proc(ImportSpec, Hotdish::Jobs::Reporter, Nil)? = nil

    def import_survey(names : Array(String)) : ImportSurvey
      ImportSurvey.new(names.compact_map { |name| @import_looks[name]? }, @import_notes)
    end

    def import_domain(spec : ImportSpec, reporter : Hotdish::Jobs::Reporter) : String
      @calls << "import_domain #{spec.name}"
      if message = @import_error
        raise Hotdish::Host::Error.new(message)
      end
      @imported << spec
      @after_import.try(&.call(spec, reporter))
      "<domain><name>#{spec.name}</name><uuid>#{spec.uuid}</uuid></domain>"
    end

    getter reverted = [] of {String, String}

    def import_revert(name : String, xml : String) : Nil
      @calls << "import_revert #{name}"
      @reverted << {name, xml}
    end

    property ping_errors = 0

    def agent_ping(name : String) : Bool
      if @ping_errors > 0
        @ping_errors -= 1
        raise Hotdish::Host::AgentUnavailable.new("pv1 dropped off")
      end
      @agent_alive
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : ExecResult
      raise Hotdish::Host::AgentUnavailable.new("agent is not answering") unless @agent_alive
      @execs << argv
      if argv == ["netplan", "apply"] || argv[2]? == Hotdish::GuestNet::Scripts::NM_ACTIVATE
        if address = @apply_switches_address
          current = @interfaces[name]? || [] of GuestInterface
          @interfaces[name] = current.map { |iface| iface.name == "eth0" ? GuestInterface.new("eth0", iface.mac, [address]) : iface }
        end
        return ExecResult.new(-1, "", "", true) if @exec_timeout_on_netplan
      end
      handler = @exec_handler
      handler ? handler.call(argv) : ExecResult.new(0, "", "")
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      @calls << "write_file #{name} #{path}"
      @written[path] = {content, mode}
    end

    def guest_interfaces(name : String) : Array(GuestInterface)
      raise Hotdish::Host::AgentUnavailable.new("agent is not answering") unless @agent_alive
      @interfaces[name]? || [] of GuestInterface
    end

    def host_stats : HostStats
      raise "unused"
    end

    def domain_stats : Array(DomainStats)
      [] of DomainStats
    end

    def capacity : Capacity
      @capacity_value
    end

    def backup(request : BackupRequest, reporter : Hotdish::Jobs::Reporter) : BackupResult
      raise "unused"
    end

    def restore(request : RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
      raise "unused"
    end

    def cancel_domain_job(name : String) : Nil
    end

    def refresh_image(image : ImageSpec, source_url : String, checksum_url : String, reporter : Hotdish::Jobs::Reporter) : String
      @calls << "refresh_image #{image.name}"
      "sha-#{image.name}"
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      ""
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      {"", offset}
    end

    def open_serial(name : String) : IO
      IO::Memory.new
    end

    def open_vnc(name : String) : IO
      raise Hotdish::Host::Error.new("no vnc in the stub")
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

  def self.wait_idle : Nil
    Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
  end

  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("josh")
  end

  def self.seed_pool(host_id : Int64 = 1_i64, cidr : String = "10.0.0.0/28", gateway : String = "10.0.0.1", excluded : Array(String) = [] of String) : Int64
    Hotdish::VMs::IpPool.add_subnet(host_id, cidr, gateway, ["1.1.1.1", "9.9.9.9"], excluded, actor)
  end

  def self.seed_ipv6(host_id : Int64 = 1_i64, cidr : String = "2001:db8:5:6::/64", gateway : String = "fe80::1", routed : Bool = false, vlan : Int32? = nil) : Int64
    Hotdish::VMs::IpPool.add_ipv6_block(host_id, cidr, gateway, ["2606:4700:4700::1111"], routed, actor, vlan)
  end

  def self.seed_key(name : String = "laptop", blob : String = "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqetwdRsQSdUQ7CgrKHZxkY5vQS0cYQ7vYUJPnWvA") : Hotdish::SSHKeys::Key
    fingerprint = "SHA256:#{name}"
    id = Hotdish.db.writer.exec("INSERT INTO ssh_keys (name, public_key, fingerprint) VALUES (?, ?, ?)", name, "ssh-ed25519 #{blob} #{name}", fingerprint).last_insert_id
    Hotdish::SSHKeys.find?(id).not_nil!
  end

  def self.install_hotdish_key : Nil
    Dir.mkdir_p(Hotdish::Paths.keys)
    File.write(Hotdish::Keys.ssh_public_key_path, "ssh-ed25519 AAAAhotdishkey hotdish\n")
  end

  def self.setup(host : StubHost = StubHost.new) : StubHost
    Hotdish::Hosts.clear
    Hotdish::Hosts.register(host)
    Hotdish::Settings.set_secret("tailscale.auth_key", "tskey-auth-spec")
    Hotdish::VMs::ImageRefresher.reset!
    Hotdish::VMs::Locks.reset!
    Hotdish::VMs::Reconciler.boot_at = Time.utc.to_unix + 3600
    Hotdish::VMs::Service.poll_interval = 5.milliseconds
    Hotdish::VMs::Service.address_timeout = 400.milliseconds
    Hotdish::VMs::Service.shutdown_timeout = 100.milliseconds
    Hotdish::VMs::Service.slow_shutdown_timeout = 100.milliseconds
    Hotdish::VMs::Service.force_off_timeout = 100.milliseconds
    Hotdish::VMs::Service.netplan_timeout = 1.second
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    Hotdish::Paths.etc = File.join(root, "etc")
    install_hotdish_key
    host
  end

  def self.params(name : String = "web01", host_id : Int64? = nil, image_id : Int64? = nil, vcpus : Int32 = 2, ram_mb : Int64 = 2048_i64, disk_gb : Int64 = 20_i64, address : String? = nil, ssh_key_ids : Array(Int64)? = nil, script_id : Int64? = nil, baseline : Bool = true, protect : Bool = true, script_ids : Array(Int64) = [] of Int64, firewall_ids : Array(Int64) = [] of Int64, ip_version : String = "both", address6 : String? = nil, os : String? = nil) : Hotdish::VMs::Service::CreateParams
    ids = script_id ? [script_id] + script_ids : script_ids
    Hotdish::VMs::Service::CreateParams.new(name, host_id, image_id, vcpus, ram_mb, disk_gb, address, ssh_key_ids, ids, baseline, protect, firewall_ids: firewall_ids, ip_version: ip_version, address6: address6, os: os)
  end
end
