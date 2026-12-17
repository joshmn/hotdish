module Hotdish
  module Web
    module Presenters
      class HostPage
        property row : Presenters::HostInventory::Row
        property tab : String
        property range : String
        property range_from : Int64? = nil
        property range_to : Int64? = nil
        property range_error : String? = nil
        property stats : HostTypes::HostStats? = nil
        property vms : Array(HostVm) = [] of HostVm
        property jobs : Array(Hotdish::Jobs::Job) = [] of Hotdish::Jobs::Job
        property job_paths : Hash({String, Int64}, String) = {} of {String, Int64} => String
        property job_places : Hash(Int64, Hotdish::Jobs::Slots::Place) = {} of Int64 => Hotdish::Jobs::Slots::Place
        property allocated_vcpus : Int32 = 0
        property allocated_ram_mb : Int64 = 0
        property charts : Array(ChartSpec) = [] of ChartSpec
        property bandwidth : BandwidthView? = nil
        property health : Array(HostVmHealth) = [] of HostVmHealth
        property smart : Array(HostTypes::SmartReport) = [] of HostTypes::SmartReport
        property disk_uses : Array(DiskUse) = [] of DiskUse
        property disk_totals : HostDiskTotals? = nil
        property smart_error : String? = nil
        property hardening : Array(HostTypes::HardeningCheck) = [] of HostTypes::HardeningCheck
        property hardening_error : String? = nil
        property hardening_summary : Hotdish::HostHardening::Checklist::Summary? = nil
        property hardening_checked_at : Int64? = nil
        property harden_error : String? = nil
        property harden_job : Int64? = nil
        property tailscale_ssh : String? = nil
        property tailscale_ssh_error : String? = nil
        property vm_firewalls : String? = nil
        property vm_firewalls_error : String? = nil
        property choices : Hotdish::HostHardening::Choices = Hotdish::HostHardening::Choices.new
        property overrides : Hash(String, String) = {} of String => String
        property panel_values : Hash(String, String) = {} of String => String
        property choices_supported : Bool = false
        property hardened : Bool = false
        property choices_changed : Bool = false
        property updates : HostTypes::PendingUpdates? = nil
        property updates_error : String? = nil
        property restarting : Array(String) = [] of String
        property upgrading : Bool = false
        property blocks : Array(SubnetBlock) = [] of SubnetBlock
        property vm_names : Hash(Int64, String) = {} of Int64 => String
        property error : String? = nil
        property fresh : Bool = false
        property checked_at : Int64? = nil
        property updates_checked_at : Int64? = nil
        property lockdown : Lockdown? = nil
        property pool : StoragePool? = nil
        property addresses : AddressSummary? = nil
        property hardware : HardwarePresenter::Report? = nil
        property iso_connected : Bool = false
        property isos : Hotdish::Isos::Listing? = nil
        property iso_users : Hash(Int64, Array(String)) = {} of Int64 => Array(String)
        property iso_folder : String = ""
        property iso_folder_set : String? = nil
        property iso_default_folder : String = ""

        def initialize(@row : Presenters::HostInventory::Row, @tab : String = "overview", @range : String = "1h")
        end

        def reboot_required? : Bool
          updates.try(&.reboot_required) || false
        end

        def live_tab? : Bool
          HostPresenter::LIVE_TABS.includes?(tab)
        end

        def checked_for(key : String) : Int64?
          key == "updates" ? updates_checked_at : checked_at
        end

        def group : String
          HostPresenter.group(tab)
        end

        def checking? : Bool
          live_tab? && !fresh
        end
      end
    end
  end
end
