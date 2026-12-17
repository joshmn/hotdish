module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Health
          def attention(row : Presenters::HostInventory::Row, outside : Int32 = 0, libvirtd_down : Bool = false) : Array(HostAttention)
            items = [] of HostAttention
            if libvirtd_down
              items << HostAttention.new("libvirtd isn't running", "Hot Dish can't start, stop or change VMs on #{row.name} until it's back. VMs already running keep running.", "link", "Open shell", "/hosts/#{row.id}/terminal")
            end
            if outside > 0
              items << HostAttention.new("#{outside} #{outside == 1 ? "VM on #{row.name} isn't" : "VMs on #{row.name} aren't"} in Hot Dish yet", "Hot Dish can see #{outside == 1 ? "it" : "them"} but doesn't manage #{outside == 1 ? "it" : "them"}.", "link", "Bring them in", "/hosts/#{row.id}/bring-in")
            end
            if row.needs_hardening
              items << HostAttention.new("Not hardened", "Harden locks down SSH and adds a firewall. Have another way in first, like IPMI or a rescue console, in case it locks you out.", "link", "Harden", Paths.new.path(row.id, "security"))
            end
            if row.too_old?
              items << HostAttention.new("Agent #{row.agent_version || "unknown"} is too old to connect", "Upgrading restarts the agent, not your VMs.", row.connected ? "upgrade" : "none", "Upgrade agent", "/hosts/#{row.id}/upgrade")
            elsif row.behind_panel?
              detail = row.choices_blocked ? "Upgrading restarts the agent, not your VMs. Your hardening choices apply once the agent is current." : "Upgrading restarts the agent, not your VMs."
              items << HostAttention.new("Agent #{row.agent_version || "unknown"} is older than the panel", detail, row.connected ? "upgrade" : "none", "Upgrade agent", "/hosts/#{row.id}/upgrade")
            end
            items
          end

          def lockdown(checks : Array(HostTypes::HardeningCheck)?, choices : Hotdish::HostHardening::Choices?, reboot : Bool, kernel : String? = nil) : Lockdown
            items = checks.try { |found| Hotdish::HostHardening::Checklist.build(found, choices).items } || [] of Hotdish::HostHardening::Checklist::Item
            rows = [] of LockdownRow
            items.each do |item|
              next unless item.group.harden? || item.group.you?
              rows << LockdownRow.new(Hotdish::HostHardening::Checklist::OFF_TITLES[item.key]? || item.title, nil, false)
            end
            if kernel
              rows << LockdownRow.new("Kernel update waiting on a reboot", kernel, false)
            elsif reboot
              rows << LockdownRow.new("Updates are waiting on a reboot", "They take effect once the host restarts.", false)
            end
            fine = items.select(&.group.fine?)
            picked = fine.select { |item| LOCKDOWN_KEYS.includes?(item.key) }.sort_by { |item| LOCKDOWN_KEYS.index(item.key) || 0 }
            picked += fine.reject { |item| LOCKDOWN_KEYS.includes?(item.key) }
            room = {LOCKDOWN_SHOWN - rows.size, 0}.max
            shown = picked.first(room)
            Lockdown.new(shown.map { |item| LockdownRow.new(item.title, nil, true) } + rows, fine.size - shown.size, !items.empty?, reboot || !kernel.nil?, fine.size, items.size, kernel)
          end

          def health_note(health : HostVmHealth?) : String?
            return unless health && health.state == "running"
            problems = [] of String
            problems << "guest agent not answering" if health.agent == "offline"
            problems << "off Tailscale" if health.tailscale == "offline"
            return if problems.empty?
            text = problems.join(", ")
            text[0].upcase + text[1..]
          end

          def health(host_id : Int64) : Array(HostVmHealth)
            store = Hotdish::Monitoring.store
            Hotdish::VMs::Repo.for_host(host_id).sort_by(&.name).map do |machine|
              state = store.vm_state(host_id, machine.name)
              agent = store.agent_state(host_id, machine.name)
              tailscale = store.tailscale(machine.name)
              HostVmHealth.new(
                machine.name,
                machine.desired_state,
                state ? (state.up ? "running" : "offline") : "unknown",
                agent ? (agent.responsive ? "online" : "offline") : "unknown",
                tailscale.nil? ? "unknown" : (tailscale ? "online" : "offline")
              )
            end
          end
        end
      end
    end
  end
end
