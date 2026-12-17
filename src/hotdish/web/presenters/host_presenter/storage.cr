module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Storage
          def load_isos(page : HostPage) : Nil
            id = page.row.id
            page.iso_folder_set = Hotdish::Isos.host_folder(id)
            page.iso_default_folder = Hotdish::Isos.default_folder
            page.iso_folder = page.iso_folder_set || page.iso_default_folder
            host = Hotdish::Hosts.get?(id)
            page.iso_connected = !host.nil?
            return unless host
            listing = Hotdish::Isos.listing(host)
            page.isos = listing
            page.iso_folder = listing.folder
            page.iso_users = Hotdish::Isos::Repo.users_for(listing.isos.map(&.id))
          end

          def load_disk_uses(page : HostPage, machines : Array(Hotdish::VMs::VM)) : Nil
            extra = Hotdish::VMs::Disks.totals
            limit = DiskUsePresenter.limit
            page.disk_uses = machines.sort_by(&.name).map do |machine|
              running = VMPresenter.state(machine, Hotdish::Monitoring.latest_vm(machine.name)) == "running"
              DiskUsePresenter.for(machine, machine.disk_gb + (extra[machine.id]? || 0_i64), running, limit: limit)
            end
            page.disk_totals = DiskUsePresenter.totals(page.disk_uses, page.stats)
          end

          def load_smart(page : HostPage, live : Hotdish::Host?) : Nil
            id = page.row.id
            if cached = Hotdish::HostCache.smart(id)
              page.smart, page.checked_at = cached
            end
            return unless page.fresh
            begin
              raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the drives can't be read") unless live
              page.smart = Hotdish::HostCache.refresh_smart(id, live)
              page.checked_at = Time.utc.to_unix
            rescue error : Hotdish::Host::Error
              page.smart_error = VMPresenter.sentence(error.message || "Couldn't read the drives.")
            end
          end
        end
      end
    end
  end
end
