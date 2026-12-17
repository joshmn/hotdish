module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Protection
          def load_backup_facts(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            page.last_backup = Hotdish::Backups::Store.latest(vm.id)
            page.last_success = Hotdish::Backups::Store.latest_success(vm.id)
            page.backup_schedule = Hotdish::Backups::Schedules.for_vm(vm.id)
            page.next_backup_at = Hotdish::Backups::Service.last_and_next_all([vm.id])[vm.id]?.try(&.[1])
            page.host_neighbours = Hotdish::VMs::Repo.for_host(vm.host_id).count { |other| other.id != vm.id }
            page.last_drill = Hotdish::Backups::Store.last_drill(vm.id)
          end

          def load_overview_extras(page : VmPage, vm : Hotdish::VMs::VM, now : Time = Time.utc) : Nil
            unix = now.to_unix
            month = Hotdish::Monitoring::Bandwidth.month_start(now)
            page.month_out_bytes = Hotdish::Monitoring::Bandwidth.total(vm.host_id, "vm:#{vm.name}", month.to_unix, month.shift(months: 1).to_unix, unix).tx
          end

          def load_snapshots(page : VmPage, vm : Hotdish::VMs::VM) : Nil
            page.snapshot_failure = SnapshotsPresenter.failure(vm.id)
            page.snapshot_schedule = SnapshotsPresenter.schedule_view(vm.id)
            page.snapshots = Hotdish::Snapshots::Service.list(vm)
            page.snapshot_rows = SnapshotsPresenter.rows(page.snapshots, page.active_job, Hotdish::Snapshots::Store.autos(vm.id))
            page.snapshots_frozen = Hotdish::Snapshots::Service.frozen?(vm)
          rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
            page.snapshot_error = VMPresenter.sentence(error.message)
          end
        end
      end
    end
  end
end
