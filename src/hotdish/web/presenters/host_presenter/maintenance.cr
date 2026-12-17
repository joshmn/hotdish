module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Maintenance
          def load_hardening(page : HostPage, live : Hotdish::Host?) : Nil
            id = page.row.id
            page.harden_error = Hotdish::HostHardening.last_error(id)
            page.harden_job = Hotdish::HostHardening.running_job(id)
            page.hardening = Hotdish::HostHardening.cached(id) || [] of HostTypes::HardeningCheck
            page.hardening_checked_at = Hotdish.db.reader.query_one?("SELECT hardening_checked_at FROM hosts WHERE id = ?", id, as: Int64?) unless page.hardening.empty?
            if page.fresh
              begin
                raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the checks can't run") unless live
                page.hardening = Hotdish::HostHardening.refresh(id, live)
                page.hardening_checked_at = Time.utc.to_unix
              rescue error : Hotdish::Host::Error
                page.hardening_error = VMPresenter.sentence(error.message || "Couldn't run the checks.")
              end
            end
            page.choices = Hotdish::HostHardening::Policy.effective(id)
            page.overrides = Hotdish::HostHardening::Policy.overrides(id)
            page.panel_values = Hotdish::HostHardening::Policy.defaults
            page.choices_supported = Hotdish::HostHardening.choices_supported?(id)
            page.hardened = Hotdish::HostHardening.hardened?(id)
            page.choices_changed = Hotdish::HostHardening.choices_changed?(id)
            page.hardening_summary = Hotdish::HostHardening::Checklist.build(page.hardening, page.choices) unless page.hardening.empty?
          end

          def load_tailscale_ssh(page : HostPage, live : Hotdish::Host?) : Nil
            id = page.row.id
            page.tailscale_ssh = Hotdish::HostCache.tailscale_ssh(id)
            return unless page.fresh
            return page.tailscale_ssh_error = "This host isn't connected right now." unless live
            page.tailscale_ssh = Hotdish::HostCache.refresh_tailscale_ssh(id, live)
          rescue error : Hotdish::Host::Error
            page.tailscale_ssh_error = VMPresenter.sentence(error.message || "Couldn't read the Tailscale SSH state.")
          end

          def load_vm_firewalls(page : HostPage, live : Hotdish::Host?) : Nil
            return unless page.fresh
            return page.vm_firewalls_error = "This host isn't connected right now." unless live
            page.vm_firewalls = live.vm_firewalls
          rescue error : Hotdish::Host::Error
            page.vm_firewalls_error = VMPresenter.sentence(error.message || "Couldn't read whether VM firewalls are on.")
          end

          def load_updates(page : HostPage, live : Hotdish::Host?, machines : Array(Hotdish::VMs::VM)) : Nil
            id = page.row.id
            page.restarting = Hosts::HostUpdates.new.restarting(machines)
            page.upgrading = Hosts::HostUpdates.new.upgrading?(id)
            if cached = Hotdish::HostCache.updates(id)
              page.updates, page.updates_checked_at = cached
            end
            return unless page.fresh
            begin
              raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the updates can't be read") unless live
              page.updates = Hotdish::HostCache.refresh_updates(id, live)
              page.updates_checked_at = Time.utc.to_unix
            rescue error : Hotdish::Host::Error
              page.updates_error = VMPresenter.sentence(error.message || "Couldn't read the updates.")
            end
          end
        end
      end
    end
  end
end
