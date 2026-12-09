require "./host/types"
require "./host/move_types"
require "./host/iso_types"
require "./host/panel_types"
require "./host/image_types"
require "./host/import_types"
require "./host_hardening/choices"
require "./jobs/reporter"

module Hotdish
  abstract class Host
    include HostTypes

    class Error < Exception
    end

    class NotFound < Error
    end

    class AgentUnavailable < Error
    end

    COMPILED_ARCH = {% if flag?(:aarch64) %}"arm64"{% else %}"amd64"{% end %}

    getter id : Int64
    getter name : String
    property arch : String = COMPILED_ARCH

    def initialize(@id : Int64, @name : String)
    end

    abstract def online? : Bool

    abstract def list_domains : Array(DomainInfo)
    abstract def domain(name : String) : DomainInfo?

    abstract def provision(spec : ProvisionSpec, reporter : Jobs::Reporter) : String
    abstract def power(name : String, action : PowerAction) : Nil
    abstract def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    abstract def grow_disk(name : String, disk_gb : Int64) : Nil
    abstract def remove_domain(name : String) : Nil
    abstract def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil

    def set_ip_filter(name : String, mac : String, address : String) : Nil
      set_ip_filter(name, mac, [address])
    end

    def harden(action : String) : String
      raise Error.new("#{@name} can't be hardened from the panel")
    end

    def harden_apply(choices : HostHardening::Choices) : String
      return harden("apply") if choices.factory?
      raise Error.new(HostHardening::Choices.update_message(@name))
    end

    def hardening(choices : HostHardening::Choices) : Array(HardeningCheck)
      hardening
    end

    def hardening_choices? : Bool
      false
    end

    def restores_from_urls? : Bool
      true
    end

    def move_too_old : String
      "update #{@name} to #{MOVE_AGENT_VERSION} or newer first, its agent is too old to move VMs"
    end

    def move_info : MoveInfo
      raise Error.new(move_too_old)
    end

    def move_source(name : String) : MoveSource
      raise Error.new(move_too_old)
    end

    def move_receive(request : MoveReceive, reporter : Jobs::Reporter) : MoveTransfer
      raise Error.new(move_too_old)
    end

    def move_send(request : MoveSend, reporter : Jobs::Reporter) : MoveTransfer
      raise Error.new(move_too_old)
    end

    def move_place(request : MovePlace) : String
      raise Error.new(move_too_old)
    end

    def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
      raise Error.new(move_too_old)
    end

    def sets_vm_passwords? : Bool
      false
    end

    def set_user_password(name : String, user : String, password_hash : String?) : Nil
      raise Error.new(passwords_too_old)
    end

    def passwords_too_old : String
      "update #{@name} first, its agent is too old to set passwords on VMs"
    end

    def backup_chains? : Bool
      false
    end

    def supports?(feature : String) : Bool
      true
    end

    def iso_folder(folder : String) : IsoFolder
      raise Error.new(iso_refusal)
    end

    def prepare_iso_folder(folder : String) : String
      raise Error.new(iso_refusal)
    end

    def download_iso(request : IsoDownload, reporter : Jobs::Reporter) : IsoAdded
      raise Error.new(iso_refusal)
    end

    def start_iso_upload(upload : IsoUpload) : Int64
      raise Error.new(iso_refusal)
    end

    def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      raise Error.new(iso_refusal)
    end

    def finish_iso_upload(upload : IsoUpload, sha256 : String?) : IsoAdded
      raise Error.new(iso_refusal)
    end

    def abort_iso_upload(upload_id : String) : Nil
      raise Error.new(iso_refusal)
    end

    def delete_iso(folder : String, name : String) : Nil
      raise Error.new(iso_refusal)
    end

    def provision_iso(spec : IsoInstallSpec, reporter : Jobs::Reporter) : String
      raise Error.new(iso_refusal)
    end

    def eject_iso(name : String) : Array(String)
      raise Error.new(iso_refusal)
    end

    def start_panel_bundle(upload_id : String, size_bytes : Int64) : Int64
      raise Error.new(panel_move_refusal)
    end

    def panel_bundle_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      raise Error.new(panel_move_refusal)
    end

    def install_panel(upload_id : String, sha256 : String, passphrase : String, agent_port : Int32) : PanelInstalled
      raise Error.new(panel_move_refusal)
    end

    def abort_panel_bundle(upload_id : String) : Nil
      raise Error.new(panel_move_refusal)
    end

    def remove_panel : Nil
      raise Error.new(panel_move_refusal)
    end

    def takes_panel? : Bool
      false
    end

    def panel_move_refusal : String
      "update #{@name} first, its agent is too old to take the panel"
    end

    def iso_refusal : String
      "update #{@name} first, its agent is too old to manage ISOs"
    end

    def list_images : Array(ImageFile)
      raise Error.new(images_refusal)
    end

    def fetch_image(image : ImageSpec, reporter : Jobs::Reporter) : ImageFile
      raise Error.new(images_refusal)
    end

    def delete_image(file : String) : Nil
      raise Error.new(images_refusal)
    end

    def images_refusal : String
      "update #{@name} first, its agent is too old to list, download or delete images"
    end

    def tailscale_ssh : String
      raise Error.new("#{@name} can't change Tailscale SSH")
    end

    def set_tailscale_ssh(on : Bool) : String
      raise Error.new("#{@name} can't change Tailscale SSH")
    end

    def vm_firewalls : String
      raise Error.new("update #{@name} first, its agent is too old to switch VM firewalls on or off")
    end

    def set_vm_firewalls(on : Bool) : String
      raise Error.new("update #{@name} first, its agent is too old to switch VM firewalls on or off")
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      raise Error.new("update #{@name} first, its agent is too old to put VMs on a VLAN")
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      raise Error.new("update #{@name} first, its agent is too old to remove VLANs")
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      raise Error.new(ipv6_update_message)
    end

    def ipv6? : Bool
      false
    end

    def ipv6_update_message : String
      "update #{@name} first, its agent is too old to give VMs IPv6 addresses"
    end

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(FirewallRule)?) : Nil
      raise Error.new("update #{@name} first, its agent is too old to apply firewalls")
    end

    def vm_features(name : String) : VmFeatures
      raise Error.new("update #{@name} first, its agent is too old to check this VM's settings")
    end

    def enable_vm_features(name : String) : VmFeatures
      raise Error.new("update #{@name} first, its agent is too old to change this VM's settings")
    end

    def set_vm_limits(name : String, mac : String, limits : VmLimits) : Nil
      raise Error.new("update #{@name} first, its agent is too old to set speed limits")
    end

    def vm_config(name : String) : VmConfig
      raise Error.new("update #{@name} first, its agent is too old to check this VM's settings")
    end

    def change_vm_config(name : String, change : VmConfigChange) : VmConfig
      raise Error.new("update #{@name} first, its agent is too old to change this VM's settings")
    end

    def sets_vm_limits? : Bool
      false
    end

    def shaping : HostTypes::Shaping
      HostTypes::Shaping.new
    end

    def list_snapshots(name : String) : Array(SnapshotInfo)
      raise Error.new("update #{@name} first, its agent is too old for snapshots")
    end

    def create_snapshot(name : String, snapshot : String, description : String) : SnapshotInfo
      raise Error.new("update #{@name} first, its agent is too old for snapshots")
    end

    def revert_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      raise Error.new("update #{@name} first, its agent is too old for snapshots")
    end

    def delete_snapshot(name : String, snapshot : String, reporter : Jobs::Reporter) : Nil
      raise Error.new("update #{@name} first, its agent is too old for snapshots")
    end

    def delete_all_snapshots(name : String, reporter : Jobs::Reporter) : Nil
      list_snapshots(name).reverse_each { |snapshot| delete_snapshot(name, snapshot.name, reporter) }
    end

    def rescue_enter(name : String, spec : RescueSpec, reporter : Jobs::Reporter) : String
      raise Error.new("update #{@name} first, its agent is too old for rescue mode")
    end

    def rescue_boot(name : String, spec : RescueSpec, reporter : Jobs::Reporter) : Nil
      raise Error.new("update #{@name} first, its agent is too old for rescue mode")
    end

    def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Jobs::Reporter) : Nil
      raise Error.new("update #{@name} first, its agent is too old for rescue mode")
    end

    def add_data_disk(name : String, disk : DataDisk) : DiskAttach
      raise Error.new("update #{@name} first, its agent is too old for extra disks")
    end

    def grow_data_disk(name : String, disk : DataDisk) : Bool
      raise Error.new("update #{@name} first, its agent is too old for extra disks")
    end

    def remove_data_disk(name : String, disk : DataDisk) : Nil
      raise Error.new("update #{@name} first, its agent is too old for extra disks")
    end

    def data_disks_ready? : Bool
      false
    end

    def remove_domain_keeping_data_disks(name : String) : Nil
      raise Error.new(keep_data_disks_refusal)
    end

    def keeps_data_disks? : Bool
      supports?("reinstall_keeps_disks")
    end

    def keep_data_disks_refusal : String
      "update #{@name} first, its agent is too old to keep extra disks through a reinstall, or tick Also delete the extra disks"
    end

    def ensure_private_network(key : String) : Nil
      raise Error.new("update #{@name} first, its agent is too old for private networks")
    end

    def remove_private_network(key : String) : Nil
      raise Error.new("update #{@name} first, its agent is too old for private networks")
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      raise Error.new("update #{@name} first, its agent is too old for private networks")
    end

    def detach_private_nic(name : String, mac : String) : Nil
      raise Error.new("update #{@name} first, its agent is too old for private networks")
    end

    abstract def adopt_info(name : String) : DomainInfo

    def import_survey(names : Array(String)) : ImportSurvey
      raise Error.new(import_refusal)
    end

    def import_domain(spec : ImportSpec, reporter : Jobs::Reporter) : String
      raise Error.new(import_refusal)
    end

    def import_revert(name : String, xml : String) : Nil
      raise Error.new(import_refusal)
    end

    def import_refusal : String
      "update #{@name} first, its agent is too old to bring in VMs"
    end

    def guest_filesystems(name : String) : Array(GuestFilesystem)?
      nil
    end

    def vm_disk_usage : Array(VmDiskUsage)
      [] of VmDiskUsage
    end

    abstract def agent_ping(name : String) : Bool
    abstract def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : ExecResult
    abstract def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
    abstract def guest_interfaces(name : String) : Array(GuestInterface)

    abstract def host_stats : HostStats
    abstract def domain_stats : Array(DomainStats)
    abstract def capacity : Capacity

    def hardware : Hardware?
      nil
    end

    abstract def backup(request : BackupRequest, reporter : Jobs::Reporter) : BackupResult
    abstract def restore(request : RestoreRequest, reporter : Jobs::Reporter) : Nil
    abstract def cancel_domain_job(name : String) : Nil

    abstract def refresh_image(image : ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String

    abstract def console_log(name : String, bytes : Int32 = 65536) : String
    abstract def console_read(name : String, offset : Int64) : {String, Int64}
    abstract def open_serial(name : String) : IO
    abstract def open_vnc(name : String) : IO

    abstract def pending_updates : PendingUpdates
    abstract def apt_upgrade(reporter : Jobs::Reporter) : Nil
    abstract def reboot_host : Nil
    abstract def smart : Array(SmartReport)
    abstract def hardening : Array(HardeningCheck)
    abstract def journal(lines : Int32 = 500) : String
  end
end
