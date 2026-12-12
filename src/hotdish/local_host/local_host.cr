require "socket"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "./virsh"
require "./parsers"
require "./cloud_init"
require "./guest_agent"
require "./host_sampler"
require "./hardware"
require "./domain_sampler"
require "./serial_session"
require "./streamer"
require "./image_fetcher"
require "./virt_install"
require "./snapshots"
require "../backups/checkpoints"
require "./isos"
require "./image_store"
require "./nwfilter"
require "./tuning"
require "./vm_config"
require "./crash_watch"
require "./traffic_control"
require "./rescue"
require "./data_disks"
require "../runtime"
require "../realtime/backend"
require "../realtime/root_shell"
require "./move"
require "./import"
require "./panel"
require "./helper_command"
require "./disk_inventory"
require "./inventory"
require "./console"
require "./networking"
require "./administration"
require "./vm_resources"
require "./guest_timing"
require "./guest_commands"
require "./disk_storage"
require "./provisioner"

module Hotdish
  class LocalHost < Host
    Log = ::Log.for("local_host")

    getter image_store : ImageStore

    def image_fetcher : ImageFetcher
      image_store.image_fetcher
    end

    def image_url_check : Bool
      image_store.image_url_check?
    end

    def image_url_check=(value : Bool) : Bool
      image_store.image_url_check = value
    end

    def list_images : Array(HostTypes::ImageFile)
      image_store.list_images
    end

    def fetch_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : HostTypes::ImageFile
      image_store.fetch_image(image, reporter)
    end

    def delete_image(file : String) : Nil
      image_store.delete_image(file)
    end

    def download_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : String
      image_store.download_image(image, reporter)
    end

    def check_download_url!(url : String, what : String, resolve : Bool) : Nil
      image_store.check_download_url!(url, what, resolve)
    end

    def ensure_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : Nil
      image_store.ensure_image(image, reporter)
    end

    def known_osinfo : Set(String)
      image_store.known_osinfo
    end

    def with_known_osinfo(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : HostTypes::ProvisionSpec
      image_store.with_known_osinfo(spec, reporter)
    end

    def refresh_image(image : HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
      image_store.refresh_image(image, source_url, checksum_url, reporter)
    end

    def with_image_lock(path : String, & : -> T) : T forall T
      image_store.with_image_lock(path) { yield }
    end

    getter vm_resources : VMResources

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
      vm_resources.set_resources(name, vcpus, ram_mb)
    end

    def vm_features(name : String) : HostTypes::VmFeatures
      vm_resources.vm_features(name)
    end

    def enable_vm_features(name : String) : HostTypes::VmFeatures
      vm_resources.enable_vm_features(name)
    end

    def sets_vm_limits? : Bool
      vm_resources.sets_vm_limits?
    end

    def shaping : HostTypes::Shaping
      vm_resources.shaping
    end

    def check_shaping!(limits : HostTypes::VmLimits?) : Nil
      vm_resources.check_shaping!(limits)
    end

    def set_vm_limits(name : String, mac : String, limits : HostTypes::VmLimits) : Nil
      vm_resources.set_vm_limits(name, mac, limits)
    end

    def set_cpu_weight(name : String, vcpus : Int32) : Nil
      vm_resources.set_cpu_weight(name, vcpus)
    end

    def vm_config(name : String) : HostTypes::VmConfig
      vm_resources.vm_config(name)
    end

    def change_vm_config(name : String, change : HostTypes::VmConfigChange) : HostTypes::VmConfig
      vm_resources.change_vm_config(name, change)
    end

    getter guest_timing : GuestTiming = GuestTiming.new

    def poll_interval : Time::Span
      guest_timing.poll_interval
    end

    def poll_interval=(value : Time::Span) : Time::Span
      guest_timing.poll_interval = value
    end

    def progress_interval : Time::Span
      guest_timing.progress_interval
    end

    def progress_interval=(value : Time::Span) : Time::Span
      guest_timing.progress_interval = value
    end

    def cloud_init_timeout : Time::Span
      guest_timing.cloud_init_timeout
    end

    def cloud_init_timeout=(value : Time::Span) : Time::Span
      guest_timing.cloud_init_timeout = value
    end

    def script_timeout : Time::Span
      guest_timing.script_timeout
    end

    def script_timeout=(value : Time::Span) : Time::Span
      guest_timing.script_timeout = value
    end

    def agent_wait_override : Time::Span?
      guest_timing.agent_wait_override
    end

    def agent_wait_override=(value : Time::Span?) : Time::Span?
      guest_timing.agent_wait_override = value
    end

    getter guest_commands : GuestCommands

    getter disk_storage : DiskStorage

    def grow_disk(name : String, disk_gb : Int64) : Nil
      settle_disks(name)
      disk_storage.grow_disk(name, disk_gb)
    end

    def run_pending_growth(name : String, wait : Time::Span = 5.minutes) : Nil
      disk_storage.run_pending_growth(name, wait)
    end

    def growth_pending?(name : String) : Bool
      disk_storage.growth_pending?(name)
    end

    def remove_domain(name : String) : Nil
      settle_before_removal(name)
      disk_storage.remove_domain(name)
    end

    def remove_domain_keeping_data_disks(name : String) : Nil
      settle_before_removal(name)
      disk_storage.remove_domain_keeping_data_disks(name)
    end

    getter provisioner : Provisioner

    def provision(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : String
      provisioner.provision(spec, reporter)
    end

    getter helper_command : HelperCommand = HelperCommand.new

    def sudo : Array(String)
      helper_command.sudo
    end

    def sudo=(value : Array(String)) : Array(String)
      helper_command.sudo = value
    end

    private def privileged(subcommand : Array(String)) : {String, Array(String)}
      helper_command.command(subcommand)
    end

    getter disk_inventory : DiskInventory = DiskInventory.new

    def vm_disk_usage : Array(HostTypes::VmDiskUsage)
      disk_inventory.vm_disk_usage
    end

    private def virtual_size(path : String, force : Bool = false) : Int64
      disk_inventory.virtual_size(path, force)
    end

    private def disk_sizes(path : String) : {Int64, Int64}
      disk_inventory.disk_sizes(path)
    end

    private def disk_sources(name : String) : Array(String)
      disk_inventory.disk_sources(name)
    end

    getter inventory : Inventory

    def kvm_device : String
      inventory.kvm_device
    end

    def kvm_device=(value : String) : String
      inventory.kvm_device = value
    end

    def os_release_path : String
      inventory.os_release_path
    end

    def os_release_path=(value : String) : String
      inventory.os_release_path = value
    end

    def kernel_modules_dir : String
      inventory.kernel_modules_dir
    end

    def kernel_modules_dir=(value : String) : String
      inventory.kernel_modules_dir = value
    end

    def proc_root : String
      inventory.proc_root
    end

    def proc_root=(value : String) : String
      inventory.proc_root = value
    end

    def host_sampler : HostSampler
      inventory.host_sampler
    end

    def hardware_probe : HardwareProbe
      inventory.hardware_probe
    end

    def domain_sampler : DomainSampler
      inventory.domain_sampler
    end

    def resolve_virt_type(value : String) : String
      inventory.resolve_virt_type(value)
    end

    def online? : Bool
      inventory.online?
    end

    def list_domains : Array(HostTypes::DomainInfo)
      inventory.list_domains
    end

    def domain(name : String) : HostTypes::DomainInfo?
      inventory.domain(name)
    end

    def adopt_info(name : String) : HostTypes::DomainInfo
      inventory.adopt_info(name)
    end

    def host_stats : HostTypes::HostStats
      inventory.host_stats
    end

    def capacity : HostTypes::Capacity
      inventory.capacity
    end

    def hardware : HostTypes::Hardware?
      inventory.hardware
    end

    private def domain_up?(name : String) : Bool
      inventory.domain_up?(name)
    end

    def domain_stats : Array(HostTypes::DomainStats)
      with_crashes(inventory.domain_stats)
    end

    getter console : Console

    def console_log(name : String, bytes : Int32 = 65536) : String
      console.console_log(name, bytes)
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      console.console_read(name, offset)
    end

    def open_serial(name : String) : IO
      console.open_serial(name)
    end

    def open_vnc(name : String) : IO
      console.open_vnc(name)
    end

    getter networking : Networking

    def skip_ip_filter : Bool
      networking.skip_ip_filter?
    end

    def skip_ip_filter=(value : Bool) : Bool
      networking.skip_ip_filter = value
    end

    def bridge_filter_switch : String
      networking.bridge_filter_switch
    end

    def bridge_filter_switch=(value : String) : String
      networking.bridge_filter_switch = value
    end

    def bridge_filter6_switch : String
      networking.bridge_filter6_switch
    end

    def bridge_filter6_switch=(value : String) : String
      networking.bridge_filter6_switch = value
    end

    def forward6_dir : String
      networking.forward6_dir
    end

    def forward6_dir=(value : String) : String
      networking.forward6_dir = value
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
      networking.set_ip_filter(name, mac, addresses)
    end

    def ipv6? : Bool
      networking.ipv6?
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      networking.prepare_ipv6(bridge, routed)
    end

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
      networking.set_firewall(name, mac, addresses, rules)
    end

    def ensure_private_network(key : String) : Nil
      networking.ensure_private_network(key)
    end

    def remove_private_network(key : String) : Nil
      networking.remove_private_network(key)
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      networking.attach_private_nic(name, key, mac)
    end

    def detach_private_nic(name : String, mac : String) : Nil
      networking.detach_private_nic(name, mac)
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      networking.ensure_vlan_bridge(bridge, vlan)
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      networking.remove_vlan_bridge(vlan)
    end

    getter administration : Administration

    def pending_updates : HostTypes::PendingUpdates
      administration.pending_updates
    end

    def apt_upgrade(reporter : Jobs::Reporter) : Nil
      administration.apt_upgrade(reporter)
    end

    def reboot_host : Nil
      administration.reboot_host
    end

    def smart : Array(HostTypes::SmartReport)
      administration.smart
    end

    def tailscale_ssh : String
      administration.tailscale_ssh
    end

    def set_tailscale_ssh(on : Bool) : String
      administration.set_tailscale_ssh(on)
    end

    def harden(action : String) : String
      administration.harden(action)
    end

    def harden_apply(choices : HostHardening::Choices) : String
      administration.harden_apply(choices)
    end

    def hardening_choices? : Bool
      administration.hardening_choices?
    end

    def vm_firewalls : String
      administration.vm_firewalls
    end

    def set_vm_firewalls(on : Bool) : String
      administration.set_vm_firewalls(on)
    end

    def open_root_shell(cols : Int32, rows : Int32) : Realtime::Backend
      administration.open_root_shell(cols, rows)
    end

    def journal(lines : Int32 = 500) : String
      administration.journal(lines)
    end

    def self.hardening_options_path : String
      Administration.hardening_options_path
    end

    def hardening(choices : HostHardening::Choices) : Array(HostTypes::HardeningCheck)
      administration.hardening(choices)
    end

    def hardening : Array(HostTypes::HardeningCheck)
      administration.hardening
    end

    GIB               = 1024_i64 * 1024 * 1024
    KVM_AGENT_TIMEOUT = Provisioner::KVM_AGENT_TIMEOUT
    TCG_AGENT_TIMEOUT = Provisioner::TCG_AGENT_TIMEOUT

    property backup_pipeline : Proc(HostTypes::BackupRequest, Jobs::Reporter, HostTypes::BackupResult) = ->(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) { Backups::LocalPipeline.backup(request, reporter) }
    property restore_pipeline : Proc(HostTypes::RestoreRequest, Jobs::Reporter, Nil) = ->(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) { Backups::LocalPipeline.restore(request, reporter) }
    getter agent : GuestAgent = GuestAgent.new

    def initialize(id : Int64, name : String)
      super(id, name)
      @inventory = Inventory.new(name, @disk_inventory)
      @networking = Networking.new(name, @helper_command, @inventory)
      @console = Console.new(@helper_command)
      @administration = Administration.new(@helper_command)
      @image_store = ImageStore.new(name)
      @vm_resources = VMResources.new(name, @inventory)
      @guest_commands = GuestCommands.new(@agent)
      @disk_storage = DiskStorage.new(@inventory, @disk_inventory, @networking, @agent, @guest_commands, @guest_timing, ->(vm_name : String) { reclaim_disks(vm_name) })
      @provisioner = Provisioner.new(name, @inventory, @disk_inventory, @vm_resources, @image_store, @networking, @console, @agent, @guest_commands, @guest_timing)
    end

    def self.agent_timeout(virt_type : String) : Time::Span
      virt_type == "kvm" ? KVM_AGENT_TIMEOUT : TCG_AGENT_TIMEOUT
    end

    def power(name : String, action : HostTypes::PowerAction) : Nil
      case action
      in .start?
        settle_disks(name)
        result = Virsh.run(["start", name])
        raise Virsh.failure(result) unless result.success? || result.stderr.includes?("Domain is already active")
        spawn { run_pending_growth(name) } if growth_pending?(name)
      in .shutdown?
        ignoring_not_running(Virsh.run(["shutdown", name]))
      in .force_off?
        ignoring_not_running(Virsh.run(["destroy", name]))
      in .reboot?
        Virsh.run!(["reboot", name])
      end
    end

    def agent_ping(name : String) : Bool
      agent.ping(name)
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : HostTypes::ExecResult
      agent.exec(name, argv, input, timeout)
    end

    def guest_filesystems(name : String) : Array(HostTypes::GuestFilesystem)?
      agent.filesystems(name)
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      agent.write_file(name, path, content, mode)
    end

    def sets_vm_passwords? : Bool
      true
    end

    def set_user_password(name : String, user : String, password_hash : String?) : Nil
      raise Error.new("#{user} isn't a valid username") unless CloudInit::USERNAME_PATTERN.matches?(user)
      if hash = password_hash
        raise Error.new("that password hash isn't in crypt format") unless CloudInit::PASSWORD_HASH_PATTERN.matches?(hash)
        agent.set_user_password(name, user, hash)
      else
        result = agent.exec(name, ["usermod", "-p", "!", user], timeout: 30.seconds)
        return if result.success?
        raise Error.new("couldn't lock the password for #{user} on #{name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
      end
    end

    def guest_interfaces(name : String) : Array(HostTypes::GuestInterface)
      result = Virsh.run(["domifaddr", name, "--source", "agent"], timeout: Virsh::QUICK)
      unless result.success?
        detail = result.stderr
        raise AgentUnavailable.new("the guest agent on #{name} isn't answering") if detail.includes?("agent") || detail.includes?("not running")
        raise Virsh.failure(result)
      end
      Parsers::Domifaddr.parse(result.stdout)
    end

    def backup_chains? : Bool
      true
    end

    def backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
      settle_disks(request.vm_name)
      backup_pipeline.call(request, reporter)
    end

    def restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      if request.mode.in_place?
        need_home!(request.target_vm_name)
        drop_snapshots_before_restore(request, reporter)
      end
      restore_pipeline.call(request, reporter)
    end

    def cancel_domain_job(name : String) : Nil
      result = Virsh.run(["domjobabort", name], timeout: Virsh::QUICK)
      return if result.success? || result.stderr.includes?("no job is active")
      raise Virsh.failure(result)
    end

    private def drop_snapshots_before_restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      delete_all_snapshots(request.target_vm_name, reporter)
    rescue NotFound
    end

    private def ignoring_not_running(result : Shell::Result) : Nil
      return if result.success? || result.stderr.includes?("not running") || result.stderr.includes?("not valid")
      raise Virsh.failure(result)
    end
  end
end
