module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class PageBuilder
          def page(row : Presenters::HostInventory::Row, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, fresh : Bool = false) : HostPage
            tab = "overview" unless Paths.new.page_keys.includes?(tab)
            tab = ALIASES.fetch(tab, tab) unless fresh && LIVE_TABS.includes?(tab)
            range, range_from, range_to, range_error = VMPresenter.resolve_period(range, from, to)
            page = HostPage.new(row, tab, range)
            page.fresh = fresh
            page.range_from = range_from
            page.range_to = range_to
            page.range_error = range_error
            page.stats = Hotdish::Monitoring.latest_host(row.id)
            machines = Hotdish::VMs::Repo.for_host(row.id)
            page.allocated_vcpus = machines.sum(&.vcpus)
            page.allocated_ram_mb = machines.sum(&.ram_mb.to_i64)
            live = fresh ? Hotdish::Hosts.get?(row.id) : nil
            page.updates = Hotdish::HostCache.updates(row.id).try(&.[0])
            case tab
            when "overview"
              extra = Hotdish::VMs::Disks.totals
              page.vms = machines.sort_by(&.name).map do |machine|
                stats = Hotdish::Monitoring.latest_vm(machine.name)
                written = Hotdish::Monitoring.store.host_disk(row.id, machine.name).try(&.bytes)
                HostVm.new(machine, VMPresenter.state(machine, stats), stats, written, (machine.disk_gb + (extra[machine.id]? || 0_i64)) * DiskUsePresenter::GB)
              end
              page.lockdown = Health.new.lockdown(Hotdish::HostHardening.cached(row.id), Hotdish::HostHardening::Policy.effective(row.id), page.reboot_required?, SystemText.new.kernel_waiting(row.kernel_installed, row.kernel_running))
              page.pool = Capacity.new.storage_pool(row.id)
              page.addresses = Capacity.new.address_summary(row.id)
              page.health = Health.new.health(row.id)
            when "hardware"
              page.hardware = HardwarePresenter.load(row.id)
            when "isos"
              Storage.new.load_isos(page)
            when "charts"
              page.charts = Charts.new.charts(row.id, range, range_from, range_to, page.stats)
              page.bandwidth = BandwidthPresenter.view(row.id, nil, month)
            when "storage"
              Storage.new.load_smart(page, live)
              Storage.new.load_disk_uses(page, machines)
            when "security"
              Maintenance.new.load_hardening(page, live)
              Maintenance.new.load_tailscale_ssh(page, live)
              Maintenance.new.load_vm_firewalls(page, live)
              page.checked_at = page.hardening_checked_at
            when "updates"
              Maintenance.new.load_updates(page, live, machines)
            when "jobs"
              page.jobs = Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::HOST, row.id, 50)
              page.job_paths = JobSubjects.paths_for(page.jobs)
              page.job_places = Hotdish::Jobs::Slots.places(page.jobs.select(&.waiting?).map(&.id))
            when "ips"
              page.blocks = Hotdish::VMs::IpPool.subnets(row.id).map { |subnet| SubnetBlock.new(subnet, Hotdish::VMs::IpPool.addresses(subnet.id)) }
              page.vm_names = machines.to_h { |machine| {machine.id, machine.name} }
            end
            page
          end
        end
      end
    end
  end
end
