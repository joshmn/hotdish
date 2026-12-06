require "kemal"
require "./integrations"
require "../../vms/images"
require "../../isos/rules"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../backups/schedule"
require "../../vms/limits"
require "../../snapshots/policy"
require "../presenters/api"
require "../presenters/params"
require "../../backups/store"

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

        CPU_MODE_OPTIONS = [
          SettingsForm::Option.new("host-model", "Like the host's CPU, host-model (recommended)"),
          SettingsForm::Option.new("host-passthrough", "Exactly the host's CPU, host-passthrough"),
        ]

        def self.groups : Array(SettingsForm::Card)
          [
            SettingsForm::Card.new("vm", "New VM defaults", "Starting values on the New VM form. You can change them for any one VM there. VMs you already have keep what they have, so to resize one later, use the Size section on its Settings tab. A new VM's Overview tab records what these said when it was made. A host can use its own ISO folder, set on that host's Settings tab.", [
              SettingsForm::Field.new("vm.username", "Username", "text", help: "Blank means each system's usual name: ubuntu, debian, almalinux, rocky or fedora.", rule: "username"),
              SettingsForm::Field.new("vm.vcpus", "vCPUs", "int", min: 1, max: 256),
              SettingsForm::Field.new("vm.ram_mb", "RAM (MB)", "int", min: 256, max: 4_194_304),
              SettingsForm::Field.new("vm.disk_gb", "Disk (GB)", "int", min: 1, max: 65536),
              SettingsForm::Field.new("vm.dns", "DNS servers", "text", help: "IP addresses, separated by commas.", rule: "dns"),
              SettingsForm::Field.new("vm.baseline_default", "Apply the guest baseline to new VMs", "bool"),
              SettingsForm::Field.new("vm.watchdog", "Restart the VM if it freezes", "bool", help: "Off by default. Gives new VMs a watchdog. If the system inside a VM stops responding for 30 seconds, the host restarts it and Hot Dish raises an alert. Ubuntu's cloud images don't ship the watchdog driver, so a new Ubuntu VM with this on downloads about 120 MB of extra kernel drivers on first boot, and again after each kernel update. Debian's cloud kernel already has it. A VM whose kernel crashes gets restarted with an alert either way."),
              SettingsForm::Field.new("vm.cpu_mode", "CPU model", "select", options: CPU_MODE_OPTIONS, help: "The CPU new VMs see. Like the host's CPU is a standard model close to the host's, with the features libvirt knows how to carry. Exactly the host's CPU passes the real thing through, every feature and cache detail. Pick that for software that checks the exact CPU or needs a feature the standard model leaves out. A VM moved to a host with an older CPU can lose features it was using, and software built for them can break. Only applies on hosts with KVM. VMs you already have keep what they have."),
              SettingsForm::Field.new("iso.folder", "ISO folder", "text", help: "Where hosts keep ISOs, unless a host sets its own on its Settings tab. Blank means #{IsoRules::DEFAULT_FOLDER}. A host switches to a changed folder the next time you add an ISO to it.", rule: "iso_folder", placeholder: IsoRules::DEFAULT_FOLDER),
            ], notes: ["The operating system new VMs start with is set under Images, along with which systems New VM offers."]),
            limits_card,
            backups_card,
            snapshots_card,
            SettingsForm::Card.new("capacity", "Capacity", "Hot Dish refuses to create or resize a VM that would push past these limits. They're checked only at that moment, so changing them never touches a VM that's already running.", [
              SettingsForm::Field.new("capacity.disk_overcommit", "Disk overcommit ratio", "float", help: "How much VM disk you can hand out per GB of real disk. A VM's disk only uses what the VM has written to it, so going above 1 is normal.", min: 1, max: 10),
              SettingsForm::Field.new("capacity.disk_min_free_percent", "Minimum free disk (%)", "int", help: "Real free space has to stay above this after the change.", min: 1, max: 90),
              SettingsForm::Field.new("capacity.ram_reserve_mb", "RAM reserved for the host (MB)", "int", min: 0, max: 1_048_576),
              SettingsForm::Field.new("capacity.ram_overcommit", "RAM overcommit ratio", "float", min: 0.5, max: 4),
              SettingsForm::Field.new("capacity.vcpu_ratio", "vCPU to core ratio", "float", min: 1, max: 32),
            ]),
            servers_card,
            checkins_card,
            heavy_jobs_card,
            hardening_card,
            panel_card,
            SettingsForm::Card.new("retention", "Retention", "How long the panel keeps its audit log and terminal recordings, and when it closes a terminal nobody is using.", [
              SettingsForm::Field.new("audit.retention_days", "Audit log (days)", "int", help: "Entries newer than this can't be deleted. Minimum 30.", min: 30, max: 3650),
              SettingsForm::Field.new("terminal.recording_retention_days", "Terminal recordings (days)", "int", min: 1, max: 3650),
              SettingsForm::Field.new("terminal.idle_minutes", "Close idle terminals after (minutes)", "int", min: 1, max: 1440),
            ]),
          ]
        end

        alias BackupDefaults = ::Hotdish::Backups::ScheduleDefaults

        BACKUP_FREQUENCY_OPTIONS = [
          SettingsForm::Option.new("daily", "Every day"),
          SettingsForm::Option.new("weekly", "Once a week"),
          SettingsForm::Option.new("off", "Off"),
        ]

        BACKUP_HOUR_OPTIONS = (0..23).map { |hour| SettingsForm::Option.new(hour.to_s, "#{hour.to_s.rjust(2, '0')}:00") }

        BACKUP_WEEKDAY_OPTIONS = ::Hotdish::Backups::Schedule::WEEKDAYS.map_with_index { |day, index| SettingsForm::Option.new(index.to_s, day) }

        def self.backups_card : SettingsForm::Card
          SettingsForm::Card.new("backups", "Backups",
            "Every VM follows these unless it has its own settings on its Protect tab. A change reaches every VM on the defaults, and new VMs start on them. The keep settings and the space limit kick in after each VM's next good backup.",
            [
              SettingsForm::Field.new(BackupDefaults::FREQUENCY, "Back up", "select", options: BACKUP_FREQUENCY_OPTIONS),
              SettingsForm::Field.new(BackupDefaults::WEEKDAY, "Day of the week", "select", options: BACKUP_WEEKDAY_OPTIONS, help: "Weekly backups only."),
              SettingsForm::Field.new(BackupDefaults::HOUR, "Time", "select", options: BACKUP_HOUR_OPTIONS, help: "In the panel's local time."),
              SettingsForm::Field.new(BackupDefaults::KEEP_DAILY, "Keep daily backups", "int",
                help: "Keeps the newest backup from each of this many days. Minimum 1, 7 by default.",
                min: 1, max: BackupDefaults::KEEP_DAILY_MAX.to_f),
              SettingsForm::Field.new(BackupDefaults::KEEP_WEEKLY, "Keep weekly backups", "int",
                help: "Keeps the newest backup from each of this many weeks. 0 keeps none, 4 by default.",
                min: 0, max: BackupDefaults::KEEP_WEEKLY_MAX.to_f),
              SettingsForm::Field.new(BackupDefaults::KEEP_MONTHLY, "Keep monthly backups", "int",
                help: "Keeps the newest backup from each of this many months. 0 keeps none, and that's the default.",
                min: 0, max: BackupDefaults::KEEP_MONTHLY_MAX.to_f),
              SettingsForm::Field.new(BackupDefaults::MAX_AGE_DAYS, "Delete backups older than (days)", "int",
                help: "Backups older than this get deleted even when a keep setting above would hold on to them. Blank means no age limit.",
                min: 1, max: BackupDefaults::MAX_AGE_MAX.to_f, rule: "blank", placeholder: "No limit"),
              SettingsForm::Field.new(BackupDefaults::MAX_SIZE_GB, "Most backup space per VM (GB)", "int",
                help: "If a VM's backups take up more than this in S3, Hot Dish deletes that VM's oldest backups until they fit. Blank means no limit.",
                min: 1, max: BackupDefaults::SIZE_GB_MAX.to_f, rule: "blank", placeholder: "No limit"),
              SettingsForm::Field.new("backup.full_every_days", "Take a full backup every (days)", "int",
                help: "The backups in between hold only changes. 0 makes every backup a full copy. 7 by default.",
                min: 0, max: ::Hotdish::Backups::Schedule::FULL_EVERY_MAX.to_f),
              SettingsForm::Field.new(BackupDefaults::WARN_TOTAL_GB, "Warn when all backups pass (GB)", "int",
                help: "Raises an alert when everything Hot Dish keeps in S3 (every VM plus the panel's own database) adds up to more than this. Nothing gets deleted. Blank means no warning.",
                min: 1, max: BackupDefaults::WARN_GB_MAX.to_f, rule: "blank", placeholder: "No warning"),
            ],
            notes: [
              "After each good backup, Hot Dish keeps the newest one plus the newest from each day, week and month you asked for. Then it deletes backups past the age limit, then the oldest ones until the VM fits its space limit. It never deletes the newest backup, one that's still running, or one that a kept backup builds on. If a VM still doesn't fit, you get an alert.",
              "Between full backups, Hot Dish uploads only what changed on the disk since the previous backup. Those are a lot smaller and faster.",
              "A changes-only backup needs the full backup before it and every backup in between to restore. Hot Dish restores them in order, and retention never deletes a backup a kept one still needs, so you may see more backups kept than the schedule says.",
              "Hot Dish takes a full backup on its own after anything that could throw off change tracking: taking, rolling back or deleting a snapshot, growing the disk, adding, growing or removing an extra disk, reinstalling, restoring in place, moving the VM to another host, the VM being off at backup time, or any error from the host.",
            ])
        end

        def self.limits_card : SettingsForm::Card
          fields = Hotdish::VMs::Limits::FIELDS.map do |field|
            SettingsForm::Field.new(Hotdish::VMs::Limits.setting_key(field.key), "#{field.label} (#{field.unit})", "int", help: "#{field.help} 0 means no limit.", min: 0, max: field.max.to_f)
          end
          SettingsForm::Card.new("limits", "Speed limits for new VMs",
            "Caps on how hard one VM can hit the host's disk and network, so a busy VM can't starve the others. They're off (0) by default. New VMs start with these, and VMs you already have keep theirs. To change one VM, use the Speed limits section on its Settings tab.",
            fields,
            notes: ["MB/s is megabytes per second, Mbit/s is megabits per second. 8 Mbit/s is 1 MB/s."])
        end

        def self.snapshots_card : SettingsForm::Card
          frequencies = Hotdish::Snapshots::Policy::FREQUENCY_LABELS.map { |value, label| SettingsForm::Option.new(value, label) }
          weekdays = Hotdish::Snapshots::Schedule::WEEKDAYS.map_with_index { |day, index| SettingsForm::Option.new(index.to_s, day) }
          hours = (0..23).map { |hour| SettingsForm::Option.new(hour.to_s, hour.to_s.rjust(2, '0')) }
          minutes = (0..55).step(5).map { |minute| SettingsForm::Option.new(minute.to_s, minute.to_s.rjust(2, '0')) }.to_a
          SettingsForm::Card.new("snapshots", "Automatic snapshots",
            "Hot Dish can snapshot every VM on a schedule and clear out old snapshots. Each VM can override these on its Protect tab. The ones that haven't follow what you set here.",
            [
              SettingsForm::Field.new("snapshot.frequency", "How often", "select", options: frequencies),
              SettingsForm::Field.new("snapshot.weekday", "Day", "select", options: weekdays, help: "Weekly snapshots only."),
              SettingsForm::Field.new("snapshot.hour", "Hour", "select", options: hours, help: "For daily and weekly snapshots, in the panel's local time."),
              SettingsForm::Field.new("snapshot.minute", "Minute", "select", options: minutes, help: "Hourly snapshots run this many minutes past the hour."),
              SettingsForm::Field.new("snapshot.running_only", "Only while the VM is running", "bool", help: "A stopped VM's disk doesn't change, so a new snapshot would match the last one."),
              SettingsForm::Field.new("snapshot.keep", "Keep the last", "int", help: "Automatic snapshots per VM, 1 to #{Hotdish::Snapshots::Policy::KEEP_MAX}. A VM can have #{Hotdish::Snapshots::Policy::KEEP_MAX} snapshots in all, so a VM full of ones you took by hand gets no automatic ones.", min: 1, max: Hotdish::Snapshots::Policy::KEEP_MAX.to_f),
              SettingsForm::Field.new("snapshot.max_age_days", "Delete after (days)", "int", help: "0 means they stay until the count above pushes them out.", min: 0, max: Hotdish::Snapshots::Policy::AGE_MAX.to_f),
              SettingsForm::Field.new("snapshot.max_gb", "Disk space limit per VM (GB)", "int", help: "Space all of a VM's snapshots may use on its host. Hot Dish deletes the oldest automatic ones to stay under it. 0 means no limit.", min: 0, max: Hotdish::Snapshots::Policy::GB_MAX.to_f),
            ],
            notes: [
              "Snapshots live on the same host as the VM. They don't replace backups.",
              "Each snapshot slows disk access a little while it exists. Snapshots go along when a VM moves to another host.",
              "Taking or deleting a snapshot makes the next backup a full one.",
              "Hot Dish never deletes snapshots you took by hand. If those alone go over the space limit, you get an alert. Automatic snapshots also pause, with an alert, while a host has less free disk than the minimum on the Capacity tab.",
            ])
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
              "The web panel on port 8040 is a separate decision, and opening #{port} doesn't open it. See Opening the panel to the internet, under Panel on the Defaults page.",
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

        def self.heavy_jobs_card : SettingsForm::Card
          SettingsForm::Card.new("heavy_jobs", "Heavy jobs",
            "Backups, restores, restore drills, moves and image and ISO downloads hammer a host's disk and network. This sets how many run at once on each host. The rest wait on the Jobs page and start in order.",
            [
              SettingsForm::Field.new(::Hotdish::Jobs::Slots::SETTING, "Heavy jobs at once per host", "int",
                help: "A move counts on both hosts. Power actions, snapshots, firewall changes and other quick jobs never wait. #{::Hotdish::Jobs::Slots::MIN} to #{::Hotdish::Jobs::Slots::MAX}, #{::Hotdish::Jobs::Slots::DEFAULT} by default.",
                min: ::Hotdish::Jobs::Slots::MIN.to_f, max: ::Hotdish::Jobs::Slots::MAX.to_f),
            ],
            notes: [
              "A host that can't reach this panel still runs its own scheduled backups, using the last limit it got from here.",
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

        SECTIONS = [
          {"vms", "VMs", ["vm", "limits", "backups", "snapshots", "capacity"]},
          {"servers", "Hosts", ["servers", "checkins", "heavy_jobs", "hardening"]},
          {"panel", "Panel", ["panel", "retention"]},
        ]

        TAB_LABELS = {
          "vm"         => "New VMs",
          "limits"     => "Speed limits",
          "capacity"   => "Capacity",
          "retention"  => "Retention",
          "backups"    => "Backups",
          "snapshots"  => "Snapshots",
          "servers"    => "Host connection",
          "checkins"   => "Check-ins",
          "heavy_jobs" => "Heavy jobs",
          "hardening"  => "Hardening",
          "panel"      => "Public panel",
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

          get "/api/v1/defaults/snapshots" do |env|
            Api.call(env) { snapshot_defaults_json }
          end

          post "/api/v1/defaults/snapshots" do |env|
            Api.call(env) { save_snapshot_defaults(env) }
          end

          put "/api/v1/defaults/snapshots" do |env|
            Api.call(env) { save_snapshot_defaults(env) }
          end
        end

        def self.snapshot_defaults_json : String
          {defaults: Hotdish::Snapshots::Policy.defaults}.to_json
        end

        def self.save_snapshot_defaults(env : HTTP::Server::Context) : String
          card = snapshots_card
          given = Params.from_request(env)
          params = SettingsForm.current_values(card.fields)
          Hotdish::Snapshots::Policy::SETTINGS.each do |field, key|
            value = given[field]?
            params[key] = value if value.is_a?(String)
          end
          problems = cross_check(card.fields, params)
          problems = SettingsForm.apply(card.fields, params, actor(env), "defaults", record_values: true).errors if problems.empty?
          return Api.fail(env, 422, problems.join(" ")) unless problems.empty?
          snapshot_defaults_json
        end

        def self.find_card(id : String?) : SettingsForm::Card?
          groups.find { |card| card.id == id }
        end

        def self.path(card : SettingsForm::Card) : String
          "/system/defaults/#{card.id}"
        end

        def self.section_for(card_id : String?) : {String, String, Array(String)}
          SECTIONS.find { |section| section[2].includes?(card_id) } || SECTIONS.first
        end

        def self.sections(cards : Array(SettingsForm::Card)) : Array({String, String, Array(SettingsForm::Card)})
          SECTIONS.map do |(id, label, ids)|
            {id, label, ids.compact_map { |card_id| cards.find { |card| card.id == card_id } }}
          end
        end

        def self.tabs(current : String?) : Array({String, String, Bool})
          ids = section_for(current)[2]
          groups.select { |card| ids.includes?(card.id) }.map { |card| {TAB_LABELS[card.id]? || card.title, path(card), card.id == current} }
        end

        def self.status(card : SettingsForm::Card) : {String, Bool}?
          case card.id
          when "servers"
            {Remote.public? ? "Public address" : "Tailscale", !card.warning.nil?}
          when "limits"
            {Hotdish::VMs::Limits.defaults.none? ? "Off" : "On", false}
          when "snapshots"
            {Hotdish::Snapshots::Policy.defaults.summary, false}
          when "checkins"
            {"Every #{Checkins.heartbeat_seconds} seconds", false}
          when "heavy_jobs"
            {"#{::Hotdish::Jobs::Slots.limit} at once", false}
          when "backups"
            {::Hotdish::Backups::Schedule.default(0_i64).summary.capitalize, false}
          when "hardening"
            {Settings.bool("hardening.auto") ? "Automatic" : "Manual", false}
          when "panel"
            {Settings.bool("panel.public") ? "Public" : "Private", false}
          end
        end

        def self.index(env : HTTP::Server::Context, errors : Array(String) = [] of String) : String
          title = "Defaults"
          nav = "defaults"
          sections = sections(groups).map { |(id, label, cards)| {id, label, cards.map { |card| {card, status(card)} }} }
          render "src/views/system/defaults.ecr", "src/views/layout.ecr"
        end

        def self.page(env : HTTP::Server::Context, card : SettingsForm::Card, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String) : String
          title = card.title
          nav = "defaults"
          values = SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          tabs = tabs(card.id)
          section = section_for(card.id)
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
          if keys.includes?("snapshot.frequency")
            Hotdish::Snapshots::Policy.problems(Hotdish::Snapshots::Policy.from_settings(submitted)).each { |message| errors << message }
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
          if changed.includes?(::Hotdish::Jobs::Slots::SETTING)
            Remote.checkins_changed.call
            notes << "Jobs already waiting start as soon as the new limit allows."
          end
          ::Hotdish::Backups::Store.defaults_changed(changed)
          if changed.any? { |key| BackupDefaults::KEYS.includes?(key) }
            count = ::Hotdish::Backups::Store.vms_using_defaults
            notes << "#{count} #{count == 1 ? "VM uses" : "VMs use"} the defaults for some or all of #{count == 1 ? "its" : "their"} backup settings and #{count == 1 ? "follows" : "follow"} the change." if count > 0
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
          if changed.any?(&.starts_with?("snapshot."))
            custom = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM snapshot_schedules", as: Int64)
            notes << "#{custom} #{custom == 1 ? "VM has its own snapshot schedule and keeps" : "VMs have their own snapshot schedule and keep"} what #{custom == 1 ? "it" : "they"} changed." if custom > 0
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
