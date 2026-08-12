require "kemal"
require "./integrations"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../backups/schedule"
require "../../vms/limits"

module Hotdish
  module Web
    module Routes
      module Defaults
        extend Helpers

        CONNECT_OPTIONS = [
          SettingsForm::Option.new("tailscale", "Over Tailscale (recommended)"),
          SettingsForm::Option.new("public", "Over a public address"),
        ]

        SSH_OPTIONS = HostHardening::Policy::SSH_LISTEN_LABELS.map { |value, label| SettingsForm::Option.new(value, label) }

        FIREWALL_OPTIONS = HostHardening::Policy::FIREWALL_LABELS.map { |value, label| SettingsForm::Option.new(value, label) }

        def self.groups : Array(SettingsForm::Card)
          images = Hotdish.db.reader.query_all("SELECT name FROM images WHERE enabled = 1 ORDER BY name", as: String)
          configured = Settings.string("vm.image")
          images << configured unless configured.empty? || images.includes?(configured)
          image_options = images.map { |name| SettingsForm::Option.new(name, name) }
          [
            SettingsForm::Card.new("vm", "New VM defaults", "Pre-filled on the New VM form. VMs you already have keep what they have, so use Resize on a VM to change it. Each new VM keeps a copy of these values on its Overview tab.", [
              SettingsForm::Field.new("vm.username", "Username", "text", rule: "username"),
              SettingsForm::Field.new("vm.image", "Base image", "select", options: image_options),
              SettingsForm::Field.new("vm.vcpus", "vCPUs", "int", min: 1, max: 256),
              SettingsForm::Field.new("vm.ram_mb", "RAM (MB)", "int", min: 256, max: 4_194_304),
              SettingsForm::Field.new("vm.disk_gb", "Disk (GB)", "int", min: 1, max: 65536),
              SettingsForm::Field.new("vm.dns", "DNS servers", "text", help: "IP addresses, separated by commas.", rule: "dns"),
              SettingsForm::Field.new("vm.baseline_default", "Apply the guest baseline to new VMs", "bool"),
              SettingsForm::Field.new("vm.watchdog", "Restart the VM if it freezes", "bool", help: "Off by default. Gives new VMs a watchdog: if Ubuntu inside the VM stops responding for 30 seconds, the server restarts the VM and Hot Dish raises an alert. Ubuntu's cloud images leave out the watchdog driver, so each new VM with this on downloads about 120 MB of extra kernel drivers on its first boot, and again after each kernel update. A VM whose kernel crashes is restarted with an alert either way."),
            ]),
            limits_card,
            SettingsForm::Card.new("capacity", "Capacity", "Hot Dish refuses to create or resize a VM that would push past these limits. They're checked only at that moment, so changing them never touches a VM that's already running.", [
              SettingsForm::Field.new("capacity.disk_overcommit", "Disk overcommit ratio", "float", help: "How much VM disk you can hand out per GB of real disk. A VM's disk only uses what the VM has written to it, so going above 1 is normal.", min: 1, max: 10),
              SettingsForm::Field.new("capacity.disk_min_free_percent", "Minimum free disk (%)", "int", help: "Real free space has to stay above this after the change.", min: 1, max: 90),
              SettingsForm::Field.new("capacity.ram_reserve_mb", "RAM reserved for the host (MB)", "int", min: 0, max: 1_048_576),
              SettingsForm::Field.new("capacity.ram_overcommit", "RAM overcommit ratio", "float", min: 0.5, max: 4),
              SettingsForm::Field.new("capacity.vcpu_ratio", "vCPU to core ratio", "float", min: 1, max: 32),
            ]),
            SettingsForm::Card.new("retention", "Retention", "How long records are kept.", [
              SettingsForm::Field.new("audit.retention_days", "Audit log (days)", "int", help: "Entries newer than this can't be deleted. Minimum 30.", min: 30, max: 3650),
              SettingsForm::Field.new("terminal.recording_retention_days", "Terminal recordings (days)", "int", min: 1, max: 3650),
              SettingsForm::Field.new("terminal.idle_minutes", "Close idle terminals after (minutes)", "int", min: 1, max: 1440),
            ]),
            backups_card,
            servers_card,
            checkins_card,
            hardening_card,
            panel_card,
          ]
        end

        def self.backups_card : SettingsForm::Card
          SettingsForm::Card.new("backups", "Backups",
            "Between full backups, Hot Dish uploads only what changed on the disk since the backup before. Those backups are much smaller and faster. Each VM's backup schedule can use its own number instead.",
            [
              SettingsForm::Field.new("backup.full_every_days", "Take a full backup every (days)", "int",
                help: "The backups in between hold only changes. 0 makes every backup a full copy. 7 by default.",
                min: 0, max: ::Hotdish::Backups::Schedule::FULL_EVERY_MAX.to_f),
            ],
            notes: [
              "A changes-only backup needs the full backup before it and every backup in between to restore. Hot Dish restores them in order, and retention never deletes a backup a kept one still needs, so you may see more backups kept than the schedule says.",
              "Hot Dish takes a full backup on its own after anything that could make the change tracking wrong: taking, rolling back or deleting a snapshot, growing the disk, restoring in place, moving the VM to another server, the VM being off at backup time, or any error from the server.",
            ])
        end

        def self.limits_card : SettingsForm::Card
          fields = Hotdish::VMs::Limits::FIELDS.map do |field|
            SettingsForm::Field.new(Hotdish::VMs::Limits.setting_key(field.key), "#{field.label} (#{field.unit})", "int", help: "#{field.help} 0 means no limit.", min: 0, max: field.max.to_f)
          end
          SettingsForm::Card.new("limits", "Speed limits for new VMs",
            "Caps on how hard one VM can use the server's disk and network, so a busy VM can't slow down the others. They're off (0) by default. New VMs start with these. VMs you already have keep theirs, change them on each VM's Settings tab.",
            fields,
            notes: ["MB/s is megabytes per second, Mbit/s is megabits per second. 8 Mbit/s is 1 MB/s."])
        end

        def self.servers_card : SettingsForm::Card
          _, port = Remote.split_address(Remote.listen_address) rescue {"", Remote::DEFAULT_PORT}
          SettingsForm::Card.new("servers", "How hosts reach this panel",
            "Every host you add runs an agent that calls this panel on port #{port}. With Tailscale, that traffic stays on your tailnet. A public address works without Tailscale.",
            [
              SettingsForm::Field.new("agent.connect", "Hosts connect", "select", options: CONNECT_OPTIONS),
              SettingsForm::Field.new("agent.public_url", "Public address", "text", help: "The IP address or name your hosts use to reach this panel, like 203.0.113.10 or panel.example.com. Use the IP your provider gave the panel's machine.", rule: "agent_url", placeholder: "203.0.113.10"),
            ],
            notes: [
              "Port #{port} is safe to open to the internet. Every host connection needs a certificate this panel issued. Without one, the port only hands out the panel's public certificate and lets a new host join with a one-time token, which expires after an hour.",
              "The web panel on port 8040 is a separate decision. Opening #{port} doesn't open the panel itself. See the Public panel tab.",
              "Hosts you already added keep the address they were set up with. To give them a new one, use Move panel on the Hosts page. If you switch to Tailscale, hosts connecting over the public address go offline until you add them again.",
            ],
            warning: Remote.firewall_blocks_agent_port?(port || Remote::DEFAULT_PORT) ? firewall_warning(port || Remote::DEFAULT_PORT) : nil)
        end

        def self.checkins_card : SettingsForm::Card
          SettingsForm::Card.new("checkins", "Host check-ins",
            "How often your hosts check in with this panel and record numbers for the charts. Connected hosts pick up changes right away, no restart needed.",
            [
              SettingsForm::Field.new(Checkins::HEARTBEAT_KEY, "Check in every (seconds)", "int",
                help: "Checking in more often spots a dead host sooner, at the cost of a little more traffic. A host that misses 3 check-ins in a row shows as offline. The Host stopped checking in rule (Monitoring, then Rules) has to wait at least 3 times this long, so if you need a bigger number, raise that rule first. #{Checkins::HEARTBEAT_MIN} to #{Checkins::HEARTBEAT_MAX}, #{Checkins::HEARTBEAT_DEFAULT} by default.",
                min: Checkins::HEARTBEAT_MIN.to_f, max: Checkins::HEARTBEAT_MAX.to_f),
              SettingsForm::Field.new(Checkins::SAMPLE_KEY, "Record chart samples every (seconds)", "int",
                help: "How often each host, and the panel's machine, records CPU, memory, disk and network use for the live charts. Lower makes smoother charts, higher means less traffic and less work. Charts older than an hour use per-minute numbers either way. #{Checkins::SAMPLE_MIN} to #{Checkins::SAMPLE_MAX}, #{Checkins::SAMPLE_DEFAULT} by default.",
                min: Checkins::SAMPLE_MIN.to_f, max: Checkins::SAMPLE_MAX.to_f),
            ],
            notes: [
              "Hosts running an older agent than this panel check in at least every #{Checkins::HEARTBEAT_DEFAULT} seconds and record every #{Checkins::SAMPLE_DEFAULT} seconds until you update them.",
            ])
        end

        def self.firewall_warning(port : Int32) : String
          manual = "On the panel's machine, run: sudo nft add rule inet hotdish input tcp dport #{port} accept. To keep it after a reboot, add the line tcp dport #{port} accept inside the input chain in /etc/hotdish/hotdish.nft."
          if Remote.panel_role == Role::All
            "The firewall on the panel's machine only lets in Tailscale, so hosts can't reach port #{port} yet. Press Harden under Security on that machine's Maintenance tab (Hosts, local) to open it, or open it by hand. #{manual}"
          else
            "The panel's machine only runs the panel, so it has no hardening section, and the installer's firewall on it only lets in Tailscale. Hosts can't reach port #{port} until you open it. #{manual}"
          end
        end

        def self.hardening_card : SettingsForm::Card
          SettingsForm::Card.new("hardening", "Host hardening",
            "What Harden changes on your hosts. Each host can override them under Security on its Maintenance tab. Hosts that are already hardened keep their current settings until you press Save and apply under Security on their Maintenance tab.",
            [
              SettingsForm::Field.new("hardening.auto", "Harden new hosts automatically", "bool", help: "Runs once, right after a new host connects for the first time."),
              SettingsForm::Field.new("hardening.ssh_listen", "SSH listens on", "select", options: SSH_OPTIONS, help: "If you pick Tailscale only for a host that isn't on Tailscale, it acts like Anywhere with keys only. Nowhere closes SSH. The panel's Terminal still works, but if the agent stops you'll need your provider's console to get in."),
              SettingsForm::Field.new("hardening.ssh_allow", "IPs allowed to use SSH", "textarea", help: "Only used when SSH listens on is set to Only from these IPs. One per line, like 203.0.113.4 or 203.0.113.0/24.", rule: "ip_list", placeholder: "203.0.113.4"),
              SettingsForm::Field.new("hardening.ssh_keys_only", "SSH keys only", "bool", help: "Turns off SSH passwords. Bots guess passwords all day, and they can't guess a key."),
              SettingsForm::Field.new("hardening.firewall", "Host firewall", "select", options: FIREWALL_OPTIONS, help: "Replies to connections the host makes always get through, so the agent keeps working. SSH is let in the way you picked above."),
              SettingsForm::Field.new("hardening.firewall_allow", "Extra ports and addresses", "textarea", help: "Only used when Host firewall is set to Also allow these. One per line: a port like 443, a port and protocol like 51820/udp, an address like 203.0.113.4, or both like 203.0.113.4 8080.", rule: "firewall_list", placeholder: "443"),
              SettingsForm::Field.new("hardening.kernel", "Kernel network settings", "bool"),
              SettingsForm::Field.new("hardening.logs", "Keep logs, capped at 2 GB", "bool"),
              SettingsForm::Field.new("hardening.updates", "Automatic security updates", "bool"),
              SettingsForm::Field.new("hardening.time_sync", "Time sync", "bool"),
              SettingsForm::Field.new("hardening.libvirt_guests", "Shut VMs down cleanly on reboot", "bool"),
              SettingsForm::Field.new("hardening.tailscale_ssh", "Turn on Tailscale SSH at install", "bool", help: "Lets you SSH in from your tailnet without a key. Only applies to hosts on Tailscale."),
            ])
        end

        def self.panel_card : SettingsForm::Card
          SettingsForm::Card.new("panel", "Opening the panel to the internet",
            "The panel is private by default: it listens on 127.0.0.1 and you reach it through Tailscale or an SSH tunnel. If you put it behind a reverse proxy with HTTPS on a public address, turn this on first.",
            [
              SettingsForm::Field.new("panel.public", "This panel is reachable from the internet", "bool", help: "Sign-in only works over HTTPS, cookies only go out over HTTPS, and repeated failed sign-ins from one address get blocked. Two-factor is already required for every account."),
            ],
            warning: "Turning this on doesn't open anything. Your reverse proxy is what opens the panel, and the README has a Caddy example. Never open port 8040 to the internet directly, because it has no HTTPS.")
        end

        def self.sentence(message : String?) : String
          text = (message || "that didn't work").strip
          return text if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') ? text : "#{text}."
        end

        def self.fields : Array(SettingsForm::Field)
          groups.flat_map(&.fields)
        end

        TAB_LABELS = {
          "vm"        => "New VMs",
          "limits"    => "Speed limits",
          "capacity"  => "Capacity",
          "retention" => "Retention",
          "backups"   => "Backups",
          "servers"   => "Host connection",
          "checkins"  => "Check-ins",
          "hardening" => "Hardening",
          "panel"     => "Public panel",
        }

        def self.draw : Nil
          get "/system/defaults" do |env|
            index(env)
          end

          post "/system/defaults" do |env|
            save(env, groups)
          end

          get "/system/defaults/:card" do |env|
            card = find_card(env.params.url["card"]?)
            card ? page(env, card) : Integrations.not_found(env)
          end

          post "/system/defaults/:card" do |env|
            card = find_card(env.params.url["card"]?)
            card ? save(env, [card]) : Integrations.not_found(env)
          end
        end

        def self.find_card(id : String?) : SettingsForm::Card?
          groups.find { |card| card.id == id }
        end

        def self.path(card : SettingsForm::Card) : String
          "/system/defaults/#{card.id}"
        end

        def self.tabs(current : String?) : Array({String, String, Bool})
          groups.map { |card| {TAB_LABELS[card.id]? || card.title, path(card), card.id == current} }
        end

        def self.status(card : SettingsForm::Card) : {String, Bool}?
          case card.id
          when "servers"
            {Remote.public? ? "Public address" : "Tailscale", !card.warning.nil?}
          when "limits"
            {Hotdish::VMs::Limits.defaults.none? ? "Off" : "On", false}
          when "checkins"
            {"Every #{Checkins.heartbeat_seconds} seconds", false}
          when "backups"
            days = Settings.int("backup.full_every_days")
            {days <= 0 ? "Always full" : "Full every #{days} #{days == 1 ? "day" : "days"}", false}
          when "hardening"
            {Settings.bool("hardening.auto") ? "Automatic" : "Manual", false}
          when "panel"
            {Settings.bool("panel.public") ? "Public" : "Private", false}
          end
        end

        def self.index(env : HTTP::Server::Context, errors : Array(String) = [] of String) : String
          title = "Defaults"
          nav = "defaults"
          cards = groups.map { |card| {card, status(card)} }
          render "src/views/system/defaults.ecr", "src/views/layout.ecr"
        end

        def self.page(env : HTTP::Server::Context, card : SettingsForm::Card, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String) : String
          title = card.title
          nav = "defaults"
          values = SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          tabs = tabs(card.id)
          render "src/views/system/default.ecr", "src/views/layout.ecr"
        end

        def self.cross_check(all : Array(SettingsForm::Field), params : Hash(String, String)) : Array(String)
          submitted = SettingsForm.submitted_values(all, params)
          errors = [] of String
          keys = all.map(&.key)
          if keys.includes?("agent.connect") && submitted["agent.connect"]? == "public" && submitted["agent.public_url"]?.to_s.strip.empty?
            errors << "Public address: enter the address your hosts should use to reach this panel."
          end
          if keys.includes?(Checkins::HEARTBEAT_KEY)
            heartbeat = submitted[Checkins::HEARTBEAT_KEY]?.try(&.to_i?)
            offline = Checkins.offline_seconds
            if heartbeat && heartbeat.to_i64 * Checkins::MISSED > offline
              errors << "Check in every: the Host stopped checking in rule waits #{offline} seconds, and it has to be at least 3 times the check-in time. Pick #{Checkins.most_heartbeat_for(offline)} seconds or less, or raise that rule under Monitoring, then Rules first."
            end
          end
          return errors unless keys.any?(&.starts_with?("hardening."))
          values = HostHardening::Policy::SETTINGS.to_h { |key, setting| {key, submitted[setting]? || Settings.string(setting)} }
          begin
            values["ssh_allow"] = HostHardening::Policy.normalize("ssh_allow", values["ssh_allow"])
            values["firewall_allow"] = HostHardening::Policy.normalize("firewall_allow", values["firewall_allow"])
            HostHardening::Policy.validate(values).each { |message| errors << "Host hardening: #{sentence(message)}" }
          rescue HostHardening::ChoiceError
          end
          errors
        end

        def self.save(env : HTTP::Server::Context, cards : Array(SettingsForm::Card)) : String?
          all = cards.flat_map(&.fields)
          back = cards.size == 1 ? path(cards.first) : "/system/defaults"
          params = SettingsForm.params_hash(env.params.body)
          problems = cross_check(all, params)
          if problems.empty?
            result = SettingsForm.apply(all, params, actor(env), "defaults", record_values: true)
            problems = result.errors unless result.ok?
          end
          unless problems.empty?
            env.response.status_code = 422
            return page(env, cards.first, problems, SettingsForm.submitted_values(all, params)) if cards.size == 1
            return index(env, problems)
          end
          result = result.not_nil!
          notes = after_save(result.changed, result.changes)
          message = result.changes.empty? ? "Nothing changed." : (["Saved."] + notes).join(" ")
          redirect_with(env, back, "success", message)
        rescue error : Remote::Error
          redirect_with(env, back || "/system/defaults", "error", sentence(error.message || "Couldn't change the port hosts connect on."))
        end

        def self.after_save(changed : Array(String), changes : Hash(String, {String, String}) = {} of String => {String, String}) : Array(String)
          notes = [] of String
          if changed.includes?(Checkins::HEARTBEAT_KEY) || changed.includes?(Checkins::SAMPLE_KEY)
            changes[Checkins::HEARTBEAT_KEY]?.try { |pair| Checkins.changed(Checkins.clamp_heartbeat(pair[0].to_i?)) }
            Remote.checkins_changed.call
            notes << "Connected hosts switch to the new timing now."
          end
          if changed.includes?("agent.public_url") || changed.includes?("agent.connect")
            url = Settings.string("agent.public_url").strip
            Remote.remember_public_name(url) unless url.empty?
          end
          if changed.includes?("agent.connect")
            if moved = Remote.listener_restart.call
              notes << "Hosts now connect on #{moved}."
            end
            port = Remote.split_address(Remote.listen_address)[1] rescue Remote::DEFAULT_PORT
            notes << "The firewall on the panel's machine still blocks port #{port}, see the Host connection tab." if Remote.firewall_blocks_agent_port?(port)
          end
          if changed.any?(&.starts_with?("hardening.")) && !changed.all?(&.in?("hardening.auto", "hardening.tailscale_ssh"))
            count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE hardened_at IS NOT NULL AND (unhardened_at IS NULL OR hardened_at >= unhardened_at)", as: Int64)
            if count > 0
              notes << "#{count} hardened #{count == 1 ? "host keeps" : "hosts keep"} #{count == 1 ? "its" : "their"} current settings until you press Save and apply under Security on #{count == 1 ? "its" : "each one's"} Maintenance tab."
            end
          end
          notes
        end
      end
    end
  end
end
