module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class PageBuilder
          def page(vm : Hotdish::VMs::VM, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, section : String? = nil) : VmPage
            section = "setup" if tab == "run" && section.nil?
            tab = VmPage::TAB_ALIASES.fetch(tab, tab)
            tab = "overview" unless Paths.new.tab_keys.includes?(tab)
            range = (Time.utc.to_unix - vm.created_at < 86_400 ? "1h" : OVERVIEW_RANGE) if tab == "overview" && range.empty? && from.nil? && to.nil?
            range, range_from, range_to, range_error = Charts.new.resolve_period(range, from, to)
            page = VmPage.new(vm, tab, range)
            page.state_since = Hotdish::VMs::Repo.state_changed_at(vm.id)
            page.section = Paths.new.settings_section(section)
            page.range_from = range_from
            page.range_to = range_to
            page.range_error = range_error
            page.host_name = Listing.new.host_rows.find { |host| host.id == vm.host_id }.try(&.name) || "unknown"
            page.image_name = OperatingSystems.new.os_label(Hotdish::VMs::Images.find?(vm.image_id))
            page.script_names = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name)
            page.stats = Monitoring.latest_vm(vm.name)
            page.state = Listing.new.state(vm, page.stats)
            page.moving_to = Hotdish::VMs::Moving.target_name(vm.id) if page.state == "moving"
            jobs = Hotdish::Jobs.recent(20, vm.id)
            page.active_job = jobs.find { |job| !job.finished? }
            page.data_disks = Hotdish::VMs::Disks.list(vm.id)
            Configuration.new.load_pending(page, vm)
            Protection.new.load_backup_facts(page, vm)
            if vm.rescue?
              page.rescue_session = Hotdish::VMs::Rescue.find?(vm.id)
              page.rescue_password = Hotdish::VMs::Rescue.password(vm.id)
            end
            if vm.failed?
              page.failed_job = jobs.find { |job| job.status == "failed" }
              page.ssh_keys = Hotdish::SSHKeys.all
              page.images = Hotdish::VMs::Images.enabled
              page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
              page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
            end
            case tab
            when "overview"
              page.charts = Charts.new.overview_charts(vm, range, range_from, range_to)
              page.history = Activity.new.history(vm.name, vm.created_at)
              page.jobs = Hotdish::Jobs.for_vm(vm.id, 20)
              page.activity = Activity.new.activity(page.history, page.jobs)
              page.disk_use = DiskUsePresenter.for(vm, vm.disk_gb + page.data_disk_gb, page.state == "running")
              Protection.new.load_overview_extras(page, vm)
            when "monitoring"
              page.charts = Charts.new.charts(vm, range, range_from, range_to)
              page.bandwidth = BandwidthPresenter.view(vm.host_id, "vm:#{vm.name}", month)
            when "console"
              page.console_text = Activity.new.console_text(vm)
            when "protect"
              page.backups_tab = BackupsPresenter.tab(vm, ADDRESS_LIMIT)
              Protection.new.load_snapshots(page, vm)
            when "network"
              Networking.new.load_network(page, vm)
              page.network_managed = Hotdish::VMs::GuestNetwork.managed?(vm.id)
              Networking.new.load_firewalls(page, vm)
              page.dns_override = Hotdish::VMs::VmDns.for(vm.id)
              page.dns_effective = Hotdish::VMs::VmDns.effective(page.addresses, page.dns_override)
            when "settings"
              case page.section
              when "access"
                page.ssh_keys = Hotdish::SSHKeys.all
              when "setup"
                page.saved_scripts = Hotdish::VMs::Scripts.all
                Configuration.new.load_features(page, vm)
                Configuration.new.load_config(page, vm)
                page.integrations = Hotdish::GuestIntegrations.rows(vm)
              when "manage"
                page.ssh_keys = Hotdish::SSHKeys.all
                page.images = Hotdish::VMs::Images.enabled
                page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
                page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
              end
            end
            page
          end
        end
      end
    end
  end
end
