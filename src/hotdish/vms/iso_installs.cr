require "./iso_install_repository"
require "./commands/create_from_iso"
require "./commands/eject_iso"
require "./iso_system"
require "./repository"
require "./service"
require "./guest_os"
require "./iso_agent"
require "./limits"
require "./networking"
require "../isos"

module Hotdish
  module VMs
    module IsoInstalls
      record System, id : String, label : String, osinfo : String, windows : Bool, tpm : Bool, firmware : String

      SYSTEMS = [
        System.new("linux", "Linux", "linux2022", false, false, "uefi"),
        System.new("windows-11", "Windows 11", "win11", true, true, "uefi"),
        System.new("windows-10", "Windows 10", "win10", true, false, "uefi"),
        System.new("windows-server-2025", "Windows Server 2025", "win2k25", true, true, "uefi"),
        System.new("windows-server-2022", "Windows Server 2022", "win2k22", true, false, "uefi"),
        System.new("windows-server-2019", "Windows Server 2019", "win2k19", true, false, "uefi"),
        System.new("freebsd", "FreeBSD", "freebsd14.0", false, false, "uefi"),
        System.new("other", "Something else", "generic", false, false, "bios"),
      ]

      record Params,
        name : String,
        iso_id : Int64,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        system : String = "linux",
        drivers_iso_id : Int64? = nil,
        address : String? = nil,
        firmware : String? = nil,
        tpm : Bool? = nil,
        protected : Bool = true,
        firewall_ids : Array(Int64) = [] of Int64

      record Install,
        vm_id : Int64,
        iso_id : Int64?,
        iso_name : String,
        drivers_iso_id : Int64?,
        drivers_iso_name : String?,
        firmware : String,
        windows : Bool,
        tpm : Bool,
        osinfo : String,
        agent_seen_at : Int64?,
        ejected_at : Int64?,
        created_at : Int64 do
        include JSON::Serializable

        def agent_seen? : Bool
          !agent_seen_at.nil?
        end

        def ejected? : Bool
          !ejected_at.nil?
        end
      end

      COLUMNS = "vm_id, iso_id, iso_name, drivers_iso_id, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, ejected_at, created_at"

      def self.netmask(prefix : Int32) : String
        bits = prefix <= 0 ? 0_u32 : (0xFFFFFFFF_u32 << (32 - prefix.clamp(1, 32)))
        [24, 16, 8, 0].map { |shift| ((bits >> shift) & 0xFF).to_s }.join('.')
      end

      def self.system?(id : String) : System?
        IsoSystem.new.system?(id)
      end

      def self.find?(vm_id : Int64) : Install?
        IsoInstallRepository.new.find?(vm_id)
      end

      def self.waiting_for_agent?(vm_id : Int64) : Bool
        IsoInstallRepository.new.waiting_for_agent?(vm_id)
      end

      def self.pending_agent_names(host_id : Int64) : Set(String)
        IsoInstallRepository.new.pending_agent_names(host_id)
      end

      def self.agent_answered(host_id : Int64, name : String) : Bool
        IsoInstallRepository.new.agent_answered(host_id, name)
      end

      def self.create(params : Params, actor : Audit::Actor) : {VM, Int64}
        Commands::CreateFromIso.new(params, actor).call
      end

      def self.eject(vm : VM, actor : Audit::Actor) : Array(String)
        Commands::EjectIso.new(vm, actor).call
      end

      def self.ipv6_note(host : Host) : String?
        IsoSystem.new.ipv6_note(host)
      end

      module VirtInstallArch
        def self.arm?(arch : String) : Bool
          {"arm64", "aarch64"}.includes?(arch.downcase)
        end
      end
    end
  end
end
