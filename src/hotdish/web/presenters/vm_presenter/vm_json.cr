module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class VmJson
          def current_json(vm : Hotdish::VMs::VM) : NamedTuple
            current = Hotdish::VMs::Repo.find?(vm.id) || vm
            VMPresenter.json(VMPresenter.rows([current]).first)
          end

          def json(row : VmRow) : NamedTuple
            vm = row.vm
            stats = row.stats
            data_disks = Hotdish::VMs::Disks.list(vm.id)
            {
              id:              vm.id,
              name:            vm.name,
              uuid:            vm.uuid,
              host_id:         vm.host_id,
              host:            row.host_name,
              image_id:        vm.image_id,
              image:           row.image_name,
              os:              Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(row.image_name) ? "iso" : Hotdish::OsProfiles.id_for_image(row.image_name),
              os_label:        json_os_label(vm, row.image_name),
              iso_install:     Hotdish::VMs::IsoAgent.summary(vm.id),
              script_id:       vm.script_id,
              script_ids:      Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id),
              baseline:        vm.baseline?,
              protected:       vm.protected?,
              status:          row.state == "moving" ? "moving" : vm.status,
              state:           row.state,
              desired_state:   vm.desired_state,
              ip_address:      vm.ip_address,
              ipv6_address:    vm.ipv6_address,
              tailscale_ip:    vm.tailscale_ip,
              vcpus:           vm.vcpus,
              ram_mb:          vm.ram_mb,
              disk_gb:         vm.disk_gb,
              disk_total_gb:   vm.disk_gb + data_disks.sum(0_i64, &.size_gb),
              data_disks:      data_disks.map { |disk| {name: disk.name, size_gb: disk.size_gb, target: disk.target, formatted: disk.formatted, waiting_for_start: disk.pending_start} },
              mac:             vm.mac,
              username:        vm.username,
              notes:           vm.notes,
              created_at:      vm.created_at,
              updated_at:      vm.updated_at,
              cpu_percent:     stats.try(&.cpu_percent),
              memory_used_kb:  stats.try(&.memory_used_kb),
              memory_total_kb: stats.try(&.memory_total_kb),
              last_backup_at:  row.last_backup,
              next_backup_at:  row.next_backup,
              limits:          Hotdish::VMs::Limits.for(vm.id),
              rescue:          rescue_json(vm),
              autostart:       Hotdish.db.reader.query_one?("SELECT autostart FROM vms WHERE id = ?", vm.id, as: Int64) != 0,
              dns:             Hotdish::VMs::VmDns.for(vm.id),
              restart_pending: row.restart_pending,
              restart_at:      row.restart_at,
            }
          end

          def json_os_label(vm : Hotdish::VMs::VM, image_name : String) : String
            return "Installed from an ISO" if Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(image_name)
            image = Hotdish::VMs::Images.find?(vm.image_id)
            return Hotdish::VMs::Images.label_for(image) if image && image.custom?
            Hotdish::OsProfiles.for_image?(image_name).try(&.label) || image_name
          end

          def rescue_json(vm : Hotdish::VMs::VM) : NamedTuple(phase: String, error: String?, started_at: Int64, started_by: String, disk: String)?
            return nil unless vm.rescue?
            session = Hotdish::VMs::Rescue.find?(vm.id) || return nil
            {phase: session.phase, error: session.error, started_at: session.started_at, started_by: session.started_by, disk: Hotdish::VMs::Rescue::DISK_DEVICE}
          end

          def integration_json(row : Hotdish::GuestIntegrations::Row) : NamedTuple
            {
              id:           row.integration.id,
              title:        row.integration.title,
              status:       row.status.to_s.underscore,
              version:      row.integration.version,
              installed:    row.state.try { |state| {at: state.installed_at, version: state.version} },
              reason:       row.reason,
              settings_url: row.integration.settings_path,
            }
          end
        end
      end
    end
  end
end
