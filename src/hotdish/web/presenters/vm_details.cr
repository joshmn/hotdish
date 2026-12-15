require "./setup_steps"
require "./vm_protection"
require "./numa_choice"

module Hotdish
  module Web
    module Presenters
      class VMDetails
        getter password_min : Int32 = Hotdish::VMs::Password::MIN_LENGTH
        getter password_max : Int32 = Hotdish::VMs::Password::MAX_LENGTH
        getter dns_max : Int32 = Hotdish::VMs::VmDns::MAX
        getter rescue_device : String = Hotdish::VMs::Rescue::DISK_DEVICE
        getter snapshot_limit : Int32 = Hotdish::Snapshots::Service::MAX_PER_VM
        getter limit_fields : Array(Hotdish::VMs::Limits::Field) = Hotdish::VMs::Limits::FIELDS.to_a
        getter creation_labels : Hash(String, String) = Hotdish::VMs::CreatedWith::LABELS
        getter pending_changes : Array(Hotdish::VMs::Pending::Change) = [] of Hotdish::VMs::Pending::Change
        getter pending_notice : Symbol = :none
        getter reinstall_disks : String = ""
        getter iso_install : Hotdish::VMs::IsoInstalls::Install? = nil
        getter iso_primary : Hotdish::VMs::IpPool::Address? = nil
        getter iso_v6 : Hotdish::VMs::IpPool::Address? = nil
        getter iso_fields : Array({String, String, String}) = [] of {String, String, String}
        getter iso_v6_fields : Array({String, String, String}) = [] of {String, String, String}
        getter created_with : Hash(String, String)? = nil
        getter limits : Hash(String, Int32) = {} of String => Int32
        getter limit_lines : Array(String) = [] of String
        getter password_state : Hotdish::VMs::Passwords::State? = nil
        getter iso : Bool = false
        getter manual_network : Bool = false
        getter dns_refusal : String = ""
        getter ipv6_block : Bool = false
        getter ipv6_addresses : Array(Hotdish::VMs::IpPool::Address) = [] of Hotdish::VMs::IpPool::Address
        getter private_stopped : Bool = false
        getter disk_refusal : String? = nil
        getter disk_filesystem : String = "ext4"
        getter disk_steps : Hash(String, Array(String)) = {} of String => Array(String)
        getter rescue_refusal : String? = nil
        getter rescue_steps : Hotdish::VMs::RescueSteps::Steps? = nil
        getter rescue_login : String = ""
        getter rescue_error : String = ""
        getter reinstall_os : String = ""
        getter os_groups : Array({String, String, Array(Hotdish::VMs::Systems::Choice)}) = [] of {String, String, Array(Hotdish::VMs::Systems::Choice)}
        getter setup_log : String = ""
        getter setup : SetupSteps::View? = nil
        getter failed_error : String = ""
        getter integration_reasons : Hash(String, String) = {} of String => String
        getter feature_rows : Array({String, String, Bool}) = [] of {String, String, Bool}
        getter cpu_known : Bool = true
        getter cpu_label : String = ""
        getter numa : NumaChoice? = nil
        getter settings_items : Array({String, String, String}) = [] of {String, String, String}
        getter shutdown_seconds : Int32 = 0
        getter slow_shutdown_minutes : Int32 = 0
        getter script_minutes : Int32 = 0
        getter restart_at : Int64
        getter restart_zone : String
        getter console_path : String
        getter key_note : String? = nil
        getter protection : VMProtection? = nil

        def initialize(page : VmPage, query : HTTP::Params = HTTP::Params.new)
          vm = page.vm
          @restart_at = VMPresenter.default_restart_at
          @restart_zone = Upcoming.zone_label
          @console_path = Hotdish::Paths.console_log(vm.name)
          @shutdown_seconds = Hotdish::VMs::Service.shutdown_timeout.total_seconds.to_i
          @slow_shutdown_minutes = (Hotdish::VMs::Service.shutdown_timeout + Hotdish::VMs::Service.slow_shutdown_timeout).total_minutes.round.to_i
          @reinstall_disks = page.data_disks.map { |disk| "#{disk.name} (#{disk.size_gb} GB)" }.join(", ")
          if vm.provisioning? && (job = page.active_job)
            @setup = SetupSteps.for_page(page, job)
            @setup_log = job.log
            return
          end
          if vm.failed?
            if job = page.failed_job
              @setup = SetupSteps.for_page(page, job)
              @setup_log = job.log
              @failed_error = VMPresenter.sentence(job.error)
            end
            load_reinstall(vm)
            return
          end
          @pending_changes = page.pending.try(&.changes) || [] of Hotdish::VMs::Pending::Change
          @pending_notice = self.class.pending_notice(page)
          @reinstall_disks = page.data_disks.map { |disk| "#{disk.name} (#{disk.size_gb} GB)" }.join(", ")
          if page.tab == "overview"
            @key_note = self.class.key_note(Hotdish::SSHKeys.names_for_vm(vm.id))
            load_iso(vm)
          elsif page.tab == "network"
            @ipv6_addresses = page.addresses.select(&.ipv6?)
            @ipv6_block = Hotdish::VMs::IpPool.ipv6_block?(vm.host_id, Hotdish::VMs::IpPool::VlanMatch.only(page.vlan))
            @manual_network = Hotdish::VMs::GuestOs.profile_for(vm).nil?
            @dns_refusal = Hotdish::VMs::GuestOs.refusal(vm, "change its DNS servers") if @manual_network
            @private_stopped = page.state.in?("shut_off", "shutdown", "crashed", "paused", "suspended")
          elsif page.tab == "protect"
            @protection = VMProtection.new(page, query) if page.backups_tab
            load_rescue(page)
          elsif page.tab == "settings"
            @settings_items = VMPresenter::SETTINGS_SECTIONS.map { |(key, label)| {key, label, VMPresenter.settings_path(vm.name, key)} }
            case page.section
            when "details"
              @created_with = Hotdish::VMs::CreatedWith.for(vm.id)
            when "access"
              @password_state = Hotdish::VMs::Passwords.state(vm.id)
            when "setup"
              @iso = Hotdish::VMs::GuestOs.iso?(vm)
              @manual_network = @iso || Hotdish::VMs::GuestOs.profile_for(vm).nil?
              @script_minutes = Hotdish::VMs::Service.script_seconds // 60
              @feature_rows = page.features.try { |features| VMPresenter.feature_rows(features) } || [] of {String, String, Bool}
              if config = page.config
                @cpu_known = Hotdish::HostTypes::CPU_MODES.includes?(config.saved.cpu_mode)
                @cpu_label = Hotdish::VMs::Pending.cpu_label(config.saved)
                @numa = NumaChoice.for(config, page.host_name)
              end
              sentences = VMPresenter.sentences(page.integrations.map(&.reason))
              page.integrations.each { |row| @integration_reasons[row.integration.id] = sentences[row.reason] }
            when "manage"
              load_reinstall(vm)
            else
              @iso = Hotdish::VMs::GuestOs.iso?(vm)
              current = Hotdish::VMs::Limits.for(vm.id)
              @limits = Hotdish::VMs::Limits.to_hash(current)
              @limit_lines = Hotdish::VMs::Limits.describe(current)
              @disk_refusal = Hotdish::VMs::Disks.format_refusal(vm).try { |reason| VMPresenter.sentence(reason) }
              @disk_filesystem = Hotdish::VMs::Disks.filesystem_for(vm)
              @disk_steps = page.data_disks.to_h { |disk| {disk.name, Hotdish::VMs::Disks.format_steps(disk.name, @disk_filesystem)} }
            end
          end
          load_rescue(page) if vm.rescue? && page.tab == "overview"
        end

        def self.pending_notice(page : VmPage) : Symbol
          return :none unless page.vm.ready?
          waiting = page.pending.try(&.waiting?) || false
          return :none unless waiting || page.restart
          return :full if page.tab == "settings" && page.section.in?("setup", "resources")
          page.restart ? :line : :none
        end

        private def load_iso(vm : Hotdish::VMs::VM) : Nil
          @iso_install = Hotdish::VMs::IsoInstalls.find?(vm.id)
          return unless @iso_install
          addresses = Hotdish::VMs::Repo.addresses(vm.id)
          @iso_primary = addresses.find { |entry| entry.is_primary && !entry.ipv6? } || addresses.find { |entry| !entry.ipv6? }
          @iso_v6 = addresses.find(&.ipv6?)
          if primary = @iso_primary
            @iso_fields = [{"Address", primary.address, "iso_net_address"}, {"Netmask", Hotdish::VMs::IsoInstalls.netmask(primary.prefix), "iso_net_netmask"}, {"Prefix length", primary.prefix.to_s, "iso_net_prefix"}, {"Gateway", primary.gateway, "iso_net_gateway"}, {"DNS servers", primary.dns.join(", "), "iso_net_dns"}]
          end
          if v6 = @iso_v6
            @iso_v6_fields = [{"IPv6 address", v6.address, "iso_net6_address"}, {"Prefix length", v6.prefix.to_s, "iso_net6_prefix"}, {"IPv6 gateway", v6.gateway, "iso_net6_gateway"}, {"IPv6 DNS servers", v6.dns.join(", "), "iso_net6_dns"}]
          end
        end

        private def load_reinstall(vm : Hotdish::VMs::VM) : Nil
          image = Hotdish::VMs::Images.find?(vm.image_id)
          @reinstall_os = image.try { |current| Hotdish::VMs::Images.os_id_for(current) } || Hotdish::VMs::Systems.default_id
          @os_groups = Hotdish::VMs::Systems.groups(VMPresenter.os_choices(image))
        end

        private def load_rescue(page : VmPage) : Nil
          vm = page.vm
          if vm.rescue?
            @rescue_steps = Hotdish::VMs::RescueSteps.for(vm)
            @rescue_login = Hotdish::VMs::RescueSteps.login(vm)
            @rescue_error = VMPresenter.sentence(page.rescue_session.try(&.error) || "the last rescue step didn't finish")
          else
            @rescue_refusal = Hotdish::VMs::RescueSteps.refusal(vm).try { |reason| VMPresenter.sentence(reason) }
          end
        end

        def self.key_note(names : Array(String)) : String?
          return if names.empty?
          quoted = names.map { |name| %("#{name}") }
          return "Your key #{quoted.first} is on the VM." if quoted.size == 1
          "Your keys #{quoted[0...-1].join(", ")} and #{quoted.last} are on the VM."
        end
      end
    end
  end
end
