require "./records"
require "./bandwidth_presenter"
require "./backups_presenter"
require "./snapshots_presenter"
require "../../ssh_keys"
require "../../vms/ip_pool"
require "../../private_networks"
require "../../firewalls"
require "../../vms/rescue"
require "../../vms/disks"
require "../../vms/pending"
require "../../vms/restarts"
require "../../guest_integrations"

module Hotdish
  module Web
    module Presenters
      record ActivityRow, ts : Int64, what : String, detail : String, href : String?, result : String, actor : String, source_ip : String?

      class VmPage
        TAB_ALIASES = {"charts" => "monitoring", "backups" => "protect", "snapshots" => "protect", "history" => "overview", "run" => "settings"}

        property vm : Hotdish::VMs::VM
        property tab : String
        property section : String = "details"
        property range : String
        property range_from : Int64? = nil
        property range_to : Int64? = nil
        property range_error : String? = nil
        property host_name : String = ""
        property image_name : String = ""
        property script_names : Array(String) = [] of String
        property saved_scripts : Array(Hotdish::VMs::Script) = [] of Hotdish::VMs::Script
        property images : Array(Hotdish::VMs::Image) = [] of Hotdish::VMs::Image
        property script_ids : Array(Int64) = [] of Int64
        property stats : HostTypes::DomainStats? = nil
        property state : String = "unknown"
        property active_job : Hotdish::Jobs::Job? = nil
        property failed_job : Hotdish::Jobs::Job? = nil
        property error : String? = nil
        property agent_dead : Bool = false
        property sparks : Array(Spark) = [] of Spark
        property charts : Array(ChartSpec) = [] of ChartSpec
        property bandwidth : BandwidthView? = nil
        property console_text : String = ""
        property backups_tab : BackupsPresenter::Tab? = nil
        property free_addresses : Array(FreeAddress) = [] of FreeAddress
        property ssh_keys : Array(Hotdish::SSHKeys::Key) = [] of Hotdish::SSHKeys::Key
        property history : Array(HistoryRow) = [] of HistoryRow
        property jobs : Array(Hotdish::Jobs::Job) = [] of Hotdish::Jobs::Job
        property job_paths : Hash({String, Int64}, String) = {} of {String, Int64} => String
        property addresses : Array(Hotdish::VMs::IpPool::Address) = [] of Hotdish::VMs::IpPool::Address
        property private_networks : Array(PrivateMembership) = [] of PrivateMembership
        property private_choices : Array(PrivateChoice) = [] of PrivateChoice
        property vlan : Int32? = nil
        property snapshots : Array(HostTypes::SnapshotInfo) = [] of HostTypes::SnapshotInfo
        property snapshot_rows : Array(SnapshotsPresenter::Row) = [] of SnapshotsPresenter::Row
        property snapshot_failure : SnapshotsPresenter::Failure? = nil
        property snapshot_error : String? = nil
        property snapshots_frozen : Bool = false
        property snapshot_schedule : SnapshotsPresenter::ScheduleView? = nil
        property firewalls : Array(Hotdish::Firewalls::Firewall) = [] of Hotdish::Firewalls::Firewall
        property firewall_ids : Array(Int64) = [] of Int64
        property firewall_rules : Array(Hotdish::Firewalls::Rule) = [] of Hotdish::Firewalls::Rule
        property firewall_status : Hotdish::Firewalls::Status = Hotdish::Firewalls::Status::Off
        property firewall_error : String? = nil
        property moving_to : String? = nil
        property features : HostTypes::VmFeatures? = nil
        property features_error : String? = nil
        property config : HostTypes::VmConfig? = nil
        property config_error : String? = nil
        property integrations : Array(Hotdish::GuestIntegrations::Row) = [] of Hotdish::GuestIntegrations::Row
        property pending : Hotdish::VMs::Pending::State? = nil
        property restart : Hotdish::VMs::Restarts::Scheduled? = nil
        property network_managed : Bool = true
        property dns_override : Array(String)? = nil
        property dns_effective : Array(String) = [] of String
        property rescue_session : Hotdish::VMs::Rescue::Session? = nil
        property rescue_password : String? = nil
        property data_disks : Array(Hotdish::VMs::Disks::Disk) = [] of Hotdish::VMs::Disks::Disk
        property activity : Array(ActivityRow) = [] of ActivityRow
        property last_backup : Hotdish::Backups::Backup? = nil
        property last_success : Hotdish::Backups::Backup? = nil
        property next_backup_at : Int64? = nil
        property last_drill : Hotdish::Backups::Drill? = nil
        property month_out_bytes : Float64? = nil
        property backup_schedule : Hotdish::Backups::Schedule? = nil
        property host_neighbours : Int32 = 0
        property disk_use : DiskUse? = nil
        property state_since : Int64? = nil

        def state_duration(now : Int64 = Time.utc.to_unix) : String?
          since = state_since || return
          seconds = {now - since, 0_i64}.max
          if seconds < 60
            "under a minute"
          elsif seconds < 3600
            "#{seconds // 60} min"
          elsif seconds < 86400
            "#{seconds // 3600} h"
          else
            days = seconds // 86400
            "#{days} #{days == 1 ? "day" : "days"}"
          end
        end

        def self.event_when(ts : Int64, now : Time = Time.local) : String
          at = Time.unix(ts).in(now.location)
          today = now.at_beginning_of_day
          clock = at.to_s("%H:%M")
          if at >= today
            "Today #{clock}"
          elsif at >= today.shift(days: -1)
            "Yest. #{clock}"
          else
            "#{at.to_s("%b %-d")} #{clock}"
          end
        end

        def self.event_actor(actor : String) : String?
          actor.presence unless actor.in?("system", "schedule", "scheduler")
        end

        def self.next_when(ts : Int64, now : Time = Time.local) : String
          at = Time.unix(ts).in(now.location)
          today = now.at_beginning_of_day
          clock = at.to_s("%H:%M")
          if at < today.shift(days: 1)
            at.hour >= 18 ? "Tonight at #{clock}" : "Today at #{clock}"
          elsif at < today.shift(days: 2)
            at.hour < 6 ? "Tonight at #{clock}" : "Tomorrow at #{clock}"
          else
            "#{at.to_s("%b %-d")} at #{clock}"
          end
        end

        def alternate_command : String?
          user = vm.username.presence || return
          return if vm.baseline?
          tailscale = vm.tailscale_ip.presence || return
          public = vm.ip_address.presence || return
          return unless connect_host == tailscale
          "ssh #{user}@#{public}"
        end

        def connect_host : String?
          return vm.tailscale_ip.presence if vm.baseline?
          vm.tailscale_ip.presence || vm.ip_address.presence || vm.ipv6_address.presence
        end

        def connect_command : String?
          user = vm.username.presence || return
          host = connect_host || return
          "ssh #{user}@#{host}"
        end

        def data_disk_gb : Int64
          data_disks.sum(0_i64, &.size_gb)
        end

        def disk_text : String
          return "#{vm.disk_gb} GB disk" if data_disks.empty?
          count = data_disks.size
          "#{vm.disk_gb + data_disk_gb} GB total (#{vm.disk_gb} GB system disk, #{data_disk_gb} GB on #{count} extra #{count == 1 ? "disk" : "disks"})"
        end

        def initialize(@vm : Hotdish::VMs::VM, tab : String = "overview", @range : String = "1h")
          @tab = TAB_ALIASES.fetch(tab, tab)
          @section = "setup" if tab == "run"
        end

        def last_backup_failed? : Bool
          last_backup.try(&.status) == "failed"
        end
      end
    end
  end
end
