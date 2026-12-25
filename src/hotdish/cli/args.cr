require "option_parser"
require "../paths"
require "../config"
require "./errors"
require "./size"

module Hotdish
  module CLI
    module Args
      NAME_PATTERN  = /\A[a-z][a-z0-9-]{0,62}\z/
      SINCE_PATTERN = /\A\d+[smhdw]\z/

      record Serve, role : Role?, host_driver : String?, config_path : String?
      record Admin, action : String, username : String, password_stdin : Bool, yes : Bool = false
      record Enroll, token : String?, panel : String, token_stdin : Bool
      record Repoint, url : String, restart : Bool
      record Export, path : String, passphrase_stdin : Bool
      record Import, path : String?, from_s3 : Bool, recovery_kit : String?, passphrase_stdin : Bool, force : Bool
      record Setting, key : String, value : String?
      record Login, url : String, token_stdin : Bool
      record Upgrade, check : Bool, version : String?, force : Bool, allow_downgrade : Bool
      record VMList, json : Bool
      record VMCreate, name : String, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, address : String?, image : String?, scripts : Array(String), host : String?, baseline : Bool, protected : Bool, wait : Bool, json : Bool, password : String? = nil, ssh_password : Bool = false, ip_version : String? = nil, address6 : String? = nil, os : String? = nil, iso : String? = nil, drivers : String? = nil, system : String? = nil, firmware : String? = nil, tpm : Bool? = nil, extra_ipv4 : Int32? = nil, extra_ipv6 : Int32? = nil, extra_addresses : Array(String) = [] of String, ssh_keys : Array(String)? = nil, firewalls : Array(String) = [] of String, private_networks : Array(String) = [] of String
      record VMPassword, name : String, source : String, json : Bool
      record VMPower, action : String, name : String, force : Bool, yes : Bool, wait : Bool, json : Bool
      record VMResize, name : String, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, wait : Bool, json : Bool
      record VMLimits, name : String, values : Hash(String, Int64), none : Bool, json : Bool
      record VMConfig, name : String, cpu_mode : String?, watchdog : Bool?, autostart : Bool?, return_memory : Bool?, json : Bool, numa_node : String? = nil, numa_strict : Bool? = nil
      record VMDns, name : String, servers : Array(String), range : Bool, wait : Bool, json : Bool
      record VMRestart, name : String, at : String?, cancel : Bool, wait : Bool, json : Bool
      record VMIP, name : String, address : String, wait : Bool, json : Bool, family : Int32? = nil
      record VMMove, name : String, to : String?, address : String?, force_off : Bool, check : Bool, yes : Bool, wait : Bool, json : Bool, network_by_hand : Bool = false
      record VMExec, name : String, command : String, json : Bool
      record VMSession, name : String
      record VMRescue, action : String, name : String, stop : Bool, wait : Bool, json : Bool
      record VMDisk, action : String, name : String, disk : String?, size_gb : Int64?, yes : Bool, json : Bool
      record BackupNow, name : String, wait : Bool, json : Bool
      record BackupList, name : String, json : Bool
      record BackupRestore, id : Int64, as_name : String?, in_place : Bool, confirm : String?, wait : Bool, json : Bool, host : String? = nil, address : String? = nil
      record SnapshotSchedule, name : String?, changes : Hash(String, String), reset : Bool, json : Bool
      record IPList, json : Bool
      record HostList, json : Bool
      record HostCheck, name : String, json : Bool
      record HostSet, name : String, new_vms : Bool?, return_memory : Bool?, cpu_mode : String?, json : Bool
      record HostJoinCommand, name : String?, tailscale : Bool, bridge : Bool, json : Bool
      record MakeBridge, existing : Bool
      record Audit, since : String, limit : Int32?, json : Bool

      record Parsed, positional : Array(String), after : Array(String)

      def self.scan(argv : Array(String), banner : String, & : OptionParser ->) : Parsed
        positional = [] of String
        after = [] of String
        parser = OptionParser.new
        parser.banner = "usage: hotdish #{banner}"
        parser.on("-h", "--help", "print this help and exit") { raise HelpRequested.new(parser.to_s) }
        yield parser
        parser.unknown_args do |before, behind|
          positional = before
          after = behind
        end
        parser.invalid_option { |flag| raise UsageError.new("#{flag} isn't an option here, run with -h to see them") }
        parser.missing_option { |flag| raise UsageError.new("#{flag} needs a value after it") }
        parser.parse(argv)
        Parsed.new(positional, after)
      end

      def self.exactly(parsed : Parsed, count : Int32, banner : String) : Array(String)
        raise UsageError.new("usage: hotdish #{banner}") unless parsed.positional.size == count && parsed.after.empty?
        parsed.positional
      end

      def self.vm_name!(name : String) : String
        raise UsageError.new("#{name} isn't a valid vm name. use lowercase letters, numbers and dashes, and start with a letter") unless NAME_PATTERN.matches?(name)
        name
      end

      def self.int!(value : String, label : String) : Int32
        number = value.to_i?
        raise UsageError.new("#{label} needs a whole number above 0") unless number && number > 0
        number
      end

      def self.serve(argv : Array(String)) : Serve
        role = nil
        driver = nil
        config_path = nil
        parsed = scan(argv, "serve [--role all|panel|agent] [--host-driver local|fake] [--config path]") do |parser|
          parser.on("--role ROLE", "what this process runs: all, panel (controller works too) or agent") do |value|
            role = Role.from_name?(value) || raise UsageError.new("--role takes all, panel or agent")
          end
          parser.on("--host-driver DRIVER", "local drives real libvirt, fake pretends to be a host (for development)") do |value|
            raise UsageError.new("--host-driver takes local or fake") unless value.in?("local", "fake")
            driver = value
          end
          parser.on("--config PATH", "path to the config file (default /etc/hotdish/config.yml)") { |value| config_path = value }
        end
        raise UsageError.new("serve only takes flags") unless parsed.positional.empty? && parsed.after.empty?
        Serve.new(role, driver, config_path)
      end

      def self.admin(argv : Array(String)) : Admin
        stdin = false
        yes = false
        banner = "admin create|passwd|reset-2fa [username] [--password-stdin] | admin reset-backup-key [--yes]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--password-stdin", "take the password from the first line of stdin instead of asking") { stdin = true }
          parser.on("--yes", "skip the confirmation prompt (reset-backup-key only)") { yes = true }
        end
        action = parsed.positional[0]?
        raise UsageError.new("usage: hotdish #{banner}") unless action && action.in?("create", "passwd", "reset-2fa", "reset-backup-key") && parsed.positional.size <= 2 && parsed.after.empty?
        raise UsageError.new("--password-stdin doesn't go with #{action}") if action.in?("reset-2fa", "reset-backup-key") && stdin
        if action == "reset-backup-key"
          raise UsageError.new("reset-backup-key covers the whole panel, so it takes no username") if parsed.positional.size > 1
          return Admin.new(action, "", false, yes)
        end
        raise UsageError.new("--yes is only for reset-backup-key") if yes
        Admin.new(action, parsed.positional[1]? || "admin", stdin)
      end

      def self.enroll(argv : Array(String)) : Enroll
        panel = nil
        stdin = false
        banner = "agent enroll <token> --panel <url> | agent enroll --token-stdin --panel <url>"
        parsed = scan(argv, banner) do |parser|
          parser.on("--panel URL", "where hosts reach the panel's agent port, like https://panel.example.ts.net:8041") { |value| panel = value }
          parser.on("--token-stdin", "take the enrollment token from the first line of stdin, which keeps it out of your shell history") { stdin = true }
        end
        raise UsageError.new("usage: hotdish #{banner}") unless parsed.after.empty? && parsed.positional.size == (stdin ? 0 : 1)
        panel.try { |address| Enroll.new(parsed.positional.first?, address, stdin) } || raise UsageError.new("--panel is required. use the panel's agent address from the hosts page")
      end

      def self.make_bridge(argv : Array(String)) : MakeBridge
        existing = false
        banner = "agent make-bridge [--existing]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--existing", "only print a bridge this host already has, never make one") { existing = true }
        end
        exactly(parsed, 0, banner)
        MakeBridge.new(existing)
      end

      def self.repoint(argv : Array(String)) : Repoint
        banner = "agent repoint <panel-url>"
        no_restart = false
        parsed = scan(argv, banner) do |parser|
          parser.on("--no-restart", "save the new address, but leave hotdish running as it is") { no_restart = true }
        end
        Repoint.new(exactly(parsed, 1, banner).first, !no_restart)
      end

      def self.export(argv : Array(String)) : Export
        destination = nil
        stdin = false
        banner = "export --out hotdish.tar.age [--passphrase-stdin]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--out FILE", "file to write the export to") { |value| destination = value }
          parser.on("--passphrase-stdin", "take the passphrase from the first line of stdin instead of asking") { stdin = true }
        end
        exactly(parsed, 0, banner)
        destination.try { |path| Export.new(path, stdin) } || raise UsageError.new("--out is required, say where to write the export")
      end

      def self.import(argv : Array(String)) : Import
        from_s3 = false
        kit = nil
        stdin = false
        force = false
        banner = "import <export-file> | import <database-file> --recovery-kit <kit-file> | import --from-s3 --recovery-kit <kit-file> [--passphrase-stdin] [--force]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--from-s3", "pull the latest database backup from s3") { from_s3 = true }
          parser.on("--recovery-kit FILE", "recovery kit file you downloaded from the old panel") { |value| kit = value }
          parser.on("--passphrase-stdin", "take the passphrase from the first line of stdin instead of asking") { stdin = true }
          parser.on("--force", "overwrite the database already on this machine") { force = true }
        end
        raise UsageError.new("usage: hotdish #{banner}") unless parsed.after.empty? && parsed.positional.size <= 1
        if from_s3
          raise UsageError.new("--from-s3 needs --recovery-kit") unless kit
          raise UsageError.new("--from-s3 doesn't take an export file") unless parsed.positional.empty?
        else
          raise UsageError.new("usage: hotdish #{banner}") unless parsed.positional.size == 1
        end
        Import.new(parsed.positional.first?, from_s3, kit, stdin, force)
      end

      def self.setting(argv : Array(String)) : Setting
        banner = "setting set <key> [value]"
        parsed = scan(argv, banner) { |_parser| }
        raise UsageError.new("usage: hotdish #{banner}") unless parsed.positional.size.in?(2, 3) && parsed.positional.first == "set" && parsed.after.empty?
        Setting.new(parsed.positional[1], parsed.positional[2]?)
      end

      def self.doctor(argv : Array(String)) : Nil
        banner = "doctor"
        exactly(scan(argv, banner) { |_parser| }, 0, banner)
      end

      def self.login(argv : Array(String)) : Login
        stdin = false
        banner = "login <panel-url> [--token-stdin]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--token-stdin", "take the api token from the first line of stdin instead of asking") { stdin = true }
        end
        Login.new(exactly(parsed, 1, banner).first, stdin)
      end

      def self.upgrade(argv : Array(String)) : Upgrade
        check = false
        version = nil
        force = false
        downgrade = false
        banner = "upgrade [--check] [--version vX.Y.Z] [--force] [--allow-downgrade]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--check", "say which release is available and stop, don't install it") { check = true }
          parser.on("--version TAG", "install this release tag instead of the latest") { |value| version = value }
          parser.on("--force", "install even if you already have that version") { force = true }
          parser.on("--allow-downgrade", "allow going back to an older release") { downgrade = true }
        end
        exactly(parsed, 0, banner)
        Upgrade.new(check, version, force, downgrade)
      end

      def self.vm_list(argv : Array(String)) : VMList
        json = false
        banner = "vm list [--json]"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        exactly(parsed, 0, banner)
        VMList.new(json)
      end

      def self.vm_create(argv : Array(String)) : VMCreate
        vcpus = nil
        ram = nil
        disk = nil
        address = nil
        image = nil
        os = nil
        scripts = [] of String
        host = nil
        baseline = true
        protect = true
        wait = false
        json = false
        password = nil
        ssh_password = false
        ip_version = nil
        address6 = nil
        iso = nil
        drivers = nil
        system = nil
        firmware = nil
        tpm = nil
        extra_ipv4 = nil
        extra_ipv6 = nil
        extra_addresses = [] of String
        ssh_keys = [] of String
        no_ssh_keys = false
        firewalls = [] of String
        private_networks = [] of String
        banner = "vm create <name> [--cpu 2] [--ram 4G] [--disk 40G] [--ip auto|address] [--ipv6 auto|address] [--extra-ipv4 N] [--extra-ipv6 N] [--extra-ip address] [--only-ipv4|--only-ipv6] [--os id] [--ssh-key name]... [--no-ssh-keys] [--firewall name]... [--private-network name]... [--script name]... [--host name] [--no-baseline] [--unprotected] [--password-prompt|--password-stdin|--password-hash-stdin|--generate-password] [--ssh-password] [--iso name [--drivers name] [--system linux|windows-11|...] [--firmware uefi|bios] [--tpm|--no-tpm]] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--iso NAME", "install from this ISO by hand instead of using a cloud image") { |value| iso = value }
          parser.on("--drivers NAME", "attach a second ISO as another cd drive, like virtio-win.iso") { |value| drivers = value }
          parser.on("--system ID", "what the ISO installs: linux, windows-11, windows-10, windows-server-2025, windows-server-2022, windows-server-2019, freebsd, other") { |value| system = value }
          parser.on("--firmware TYPE", "uefi or bios (ISO installs only)") { |value| firmware = value }
          parser.on("--tpm", "add a TPM to the ISO install") { tpm = true }
          parser.on("--no-tpm", "leave the TPM off the ISO install") { tpm = false }
          parser.on("--cpu N", "number of virtual cpus") { |value| vcpus = int!(value, "cpu") }
          parser.on("--ram SIZE", "memory size, like 4G or 2048M") { |value| ram = Size.ram_mb(value) }
          parser.on("--disk SIZE", "disk size in whole gigabytes, like 40G") { |value| disk = Size.disk_gb(value) }
          parser.on("--ip ADDRESS", "an address from the pool, or auto to pick the next free one") { |value| address = value == "auto" ? nil : value }
          parser.on("--ipv6 ADDRESS", "an address from the host's ipv6 block, or auto to pick one") { |value| address6 = value == "auto" ? nil : value }
          parser.on("--extra-ipv4 N", "this many more ipv4 addresses from the pool on the same network card") { |value| extra_ipv4 = int!(value, "extra-ipv4") }
          parser.on("--extra-ipv6 N", "this many more ipv6 addresses from the host's block") { |value| extra_ipv6 = int!(value, "extra-ipv6") }
          parser.on("--extra-ip ADDRESS", "a specific extra address, repeat it for more (counts toward --extra-ipv4 or --extra-ipv6)") { |value| extra_addresses << value }
          parser.on("--only-ipv4", "no ipv6 address, even if the host has a block") { ip_version = "ipv4" }
          parser.on("--only-ipv6", "no ipv4 address (the vm can't reach ipv4-only sites)") { ip_version = "ipv6" }
          parser.on("--os ID", "operating system id, see hotdish os list") { |value| os = value }
          parser.on("--image NAME", "base image name (--os is the easier way to pick)") { |value| image = value }
          parser.on("--ssh-key NAME", "put this saved ssh key on the vm, repeat it for more (without any, every saved key goes on)") { |value| ssh_keys << value }
          parser.on("--no-ssh-keys", "put no ssh keys on the vm") { no_ssh_keys = true }
          parser.on("--firewall NAME", "attach this firewall, repeat it for more") { |value| firewalls << value }
          parser.on("--private-network NAME", "join this private network, repeat it for more (it has to be on the vm's host)") { |value| private_networks << value }
          parser.on("--script NAME", "name of a saved startup script to run on first boot, repeat it for more") { |value| scripts << value }
          parser.on("--host NAME", "host to create the vm on") { |value| host = value }
          parser.on("--no-baseline", "skip the baseline script that runs inside the vm") { baseline = false }
          parser.on("--unprotected", "create the vm without delete protection") { protect = false }
          password_flags(parser) { |source| password = one_password_source(password, source) }
          parser.on("--ssh-password", "let ssh log in with this password too (off by default, keys are safer)") { ssh_password = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = vm_name!(exactly(parsed, 1, banner).first)
        raise UsageError.new("--ssh-password needs a password to go with it: add --password-prompt, --password-stdin or --generate-password") if ssh_password && password.nil?
        raise UsageError.new("pick --ssh-key or --no-ssh-keys, not both") if no_ssh_keys && !ssh_keys.empty?
        if iso.nil? && (drivers || system || firmware || !tpm.nil?)
          raise UsageError.new("--drivers, --system, --firmware and --tpm only go with --iso")
        end
        if iso && (os || image)
          raise UsageError.new("pick --iso or --os, not both")
        end
        if iso && (extra_ipv4 || extra_ipv6 || !extra_addresses.empty?)
          raise UsageError.new("--extra-ipv4, --extra-ipv6 and --extra-ip don't go with --iso, add addresses once it's installed")
        end
        if iso && (!ssh_keys.empty? || !private_networks.empty?)
          raise UsageError.new("--ssh-key and --private-network don't go with --iso, set them up once it's installed")
        end
        VMCreate.new(name, vcpus, ram, disk, address, image, scripts, host, baseline, protect, wait, json, password, ssh_password, ip_version, address6, os, iso, drivers, system, firmware, tpm, extra_ipv4, extra_ipv6, extra_addresses, no_ssh_keys ? [] of String : (ssh_keys.empty? ? nil : ssh_keys), firewalls, private_networks)
      end

      def self.vm_password(argv : Array(String)) : VMPassword
        source = nil
        json = false
        banner = "vm password <name> [--password-prompt|--password-stdin|--password-hash-stdin|--generate-password|--remove] [--json]"
        parsed = scan(argv, banner) do |parser|
          password_flags(parser) { |value| source = one_password_source(source, value) }
          parser.on("--remove", "remove the password, so only ssh keys can log in") { source = one_password_source(source, "remove") }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        chosen = source.try(&.itself) || "prompt"
        VMPassword.new(vm_name!(exactly(parsed, 1, banner).first), chosen, json)
      end

      private def self.password_flags(parser : OptionParser, &block : String ->) : Nil
        parser.on("--password-prompt", "type the password for the vm's user (asked twice)") { block.call("prompt") }
        parser.on("--password-stdin", "take the password from the first line of stdin instead of asking") { block.call("stdin") }
        parser.on("--password-hash-stdin", "take a crypt hash like $6$... from the first line of stdin") { block.call("hash-stdin") }
        parser.on("--generate-password", "have the panel make a password and print it once, here") { block.call("generate") }
      end

      private def self.one_password_source(current : String?, source : String) : String
        raise UsageError.new("give the password one way only") if current && current != source
        source
      end

      def self.vm_power(action : String, argv : Array(String)) : VMPower
        force = false
        yes = false
        wait = false
        json = false
        banner = "vm #{action} <name>#{action == "stop" ? " [--force]" : ""}#{action == "delete" ? " [--yes]" : ""} [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--force", "pull the power instead of shutting down cleanly") { force = true } if action == "stop"
          parser.on("--yes", "skip typing the vm name to confirm") { yes = true } if action == "delete"
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        VMPower.new(action, vm_name!(exactly(parsed, 1, banner).first), force, yes, wait, json)
      end

      def self.vm_resize(argv : Array(String)) : VMResize
        vcpus = nil
        ram = nil
        disk = nil
        restart = false
        wait = false
        json = false
        banner = "vm resize <name> [--cpu 4] [--ram 8G] [--disk 80G] [--restart] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--cpu N", "number of virtual cpus") { |value| vcpus = int!(value, "cpu") }
          parser.on("--ram SIZE", "memory size, like 8G") { |value| ram = Size.ram_mb(value) }
          parser.on("--disk SIZE", "new disk size (disks can only grow)") { |value| disk = Size.disk_gb(value) }
          parser.on("--restart", "restart the vm now so the cpu and memory changes apply") { restart = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = vm_name!(exactly(parsed, 1, banner).first)
        raise UsageError.new("give at least one of --cpu, --ram or --disk to change") unless vcpus || ram || disk
        VMResize.new(name, vcpus, ram, disk, restart, wait, json)
      end

      CPU_MODE_NAMES = {"host-model", "host-passthrough"}

      def self.on_off!(value : String, flag : String) : Bool
        case value.downcase
        when "on", "yes", "true"  then true
        when "off", "no", "false" then false
        else                           raise UsageError.new("--#{flag} takes on or off")
        end
      end

      def self.vm_config(argv : Array(String)) : VMConfig
        cpu_mode = nil
        watchdog = nil
        autostart = nil
        return_memory = nil
        numa_node = nil
        numa_strict = nil
        json = false
        banner = "vm config <name> [--cpu-model host-model|host-passthrough] [--numa-node any|<node>] [--numa-strict on|off] [--watchdog on|off] [--autostart on|off] [--return-memory on|off] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--cpu-model MODE", "host-model or host-passthrough (applies after a restart)") do |value|
            raise UsageError.new("--cpu-model takes host-model or host-passthrough") unless CPU_MODE_NAMES.includes?(value)
            cpu_mode = value
          end
          parser.on("--numa-node NODE", "pin the vm to one numa node, like 0, or any (applies after a restart)") do |value|
            raise UsageError.new("--numa-node takes any or a node number, like 0") unless value.downcase == "any" || value.matches?(/\A\d{1,5}\z/)
            numa_node = value.downcase
          end
          parser.on("--numa-strict STATE", "only use memory from the pinned node, on or off (applies after a restart)") { |value| numa_strict = on_off!(value, "numa-strict") }
          parser.on("--watchdog STATE", "restart the vm if it freezes, on or off (applies after a restart)") { |value| watchdog = on_off!(value, "watchdog") }
          parser.on("--autostart STATE", "start the vm when its host boots, on or off") { |value| autostart = on_off!(value, "autostart") }
          parser.on("--return-memory STATE", "give memory the vm frees back to the host, on or off (applies after a restart)") { |value| return_memory = on_off!(value, "return-memory") }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        VMConfig.new(vm_name!(exactly(parsed, 1, banner).first), cpu_mode, watchdog, autostart, return_memory, json, numa_node, numa_strict)
      end

      def self.vm_dns(argv : Array(String)) : VMDns
        range = false
        wait = false
        json = false
        banner = "vm dns <name> [server ...] [--range] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--range", "go back to the dns servers from the address range") { range = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        raise UsageError.new("usage: hotdish #{banner}") if parsed.positional.empty? || !parsed.after.empty?
        name = vm_name!(parsed.positional.first)
        servers = parsed.positional[1..]
        raise UsageError.new("give dns servers or --range, not both at once") if range && !servers.empty?
        VMDns.new(name, servers, range, wait, json)
      end

      def self.vm_restart(argv : Array(String)) : VMRestart
        at = nil
        cancel = false
        wait = false
        json = false
        banner = "vm restart <name> [--at \"2026-12-06 03:00\"] [--cancel] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--at TIME", "restart at this time instead of now. it's read in the panel's time zone unless you add an offset, like 2026-12-06T03:00:00-06:00") { |value| at = value }
          parser.on("--cancel", "cancel the restart that's scheduled") { cancel = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        raise UsageError.new("--at and --cancel can't be used together") if at && cancel
        VMRestart.new(vm_name!(exactly(parsed, 1, banner).first), at.try(&.sub(' ', 'T')), cancel, wait, json)
      end

      LIMIT_FLAGS = {
        "disk-read"      => {"disk_read_mbps", "disk read speed in MB/s"},
        "disk-write"     => {"disk_write_mbps", "disk write speed in MB/s"},
        "disk-read-ops"  => {"disk_read_iops", "disk reads per second"},
        "disk-write-ops" => {"disk_write_iops", "disk writes per second"},
        "net-in"         => {"net_in_mbit", "download speed in Mbit/s"},
        "net-in-burst"   => {"net_in_burst_mb", "download burst in MB"},
        "net-out"        => {"net_out_mbit", "upload speed in Mbit/s"},
        "net-out-burst"  => {"net_out_burst_mb", "upload burst in MB"},
      }

      def self.vm_limits(argv : Array(String)) : VMLimits
        values = {} of String => Int64
        none = false
        json = false
        banner = "vm limits <name> [--disk-read MB] [--disk-write MB] [--disk-read-ops N] [--disk-write-ops N] [--net-in MBIT] [--net-out MBIT] [--net-in-burst MB] [--net-out-burst MB] [--none] [--json]"
        parsed = scan(argv, banner) do |parser|
          LIMIT_FLAGS.each do |flag, (key, help)|
            parser.on("--#{flag} N", "#{help} (0 means no limit)") { |value| values[key] = int!(value, flag).to_i64 }
          end
          parser.on("--none", "remove all of this vm's limits") { none = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = vm_name!(exactly(parsed, 1, banner).first)
        VMLimits.new(name, values, none, json)
      end

      def self.vm_ip(argv : Array(String)) : VMIP
        wait = false
        json = false
        banner = "vm ip <name> <address|auto-ipv6> [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name, address = exactly(parsed, 2, banner)
        return VMIP.new(vm_name!(name), "auto", wait, json, 6) if address == "auto-ipv6"
        VMIP.new(vm_name!(name), address, wait, json, address.includes?(':') ? 6 : nil)
      end

      def self.vm_move(argv : Array(String)) : VMMove
        to = nil
        address = nil
        force_off = false
        check = false
        yes = false
        wait = false
        json = false
        by_hand = false
        banner = "vm move <name> --to <host> [--address <ip>] [--force-off] [--network-by-hand] [--check] [--yes] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--to HOST", "the host to move to, by name or id. leave it out to list the hosts") { |value| to = value }
          parser.on("--address IP", "the address to use on the new host (defaults to the next free one)") { |value| address = value }
          parser.on("--force-off", "cut the power if the vm doesn't shut down in time") { force_off = true }
          parser.on("--network-by-hand", "for a vm hot dish can't write network settings into, agree to set the new address from its console") { by_hand = true }
          parser.on("--check", "run the checks and show the plan, but don't move anything") { check = true }
          parser.on("--yes", "skip typing the vm name to confirm") { yes = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        VMMove.new(vm_name!(exactly(parsed, 1, banner).first), to, address, force_off, check, yes, wait, json, by_hand)
      end

      def self.vm_exec(argv : Array(String)) : VMExec
        json = false
        banner = "vm exec <name> [--json] -- <command>"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        raise UsageError.new("usage: hotdish #{banner}") if parsed.positional.size != 1 || parsed.after.empty?
        command = parsed.after.size == 1 ? parsed.after.first : Process.quote_posix(parsed.after)
        VMExec.new(vm_name!(parsed.positional.first), command, json)
      end

      def self.vm_session(verb : String, argv : Array(String)) : VMSession
        banner = "vm #{verb} <name>"
        parsed = scan(argv, banner) { |_parser| }
        VMSession.new(vm_name!(exactly(parsed, 1, banner).first))
      end

      DISK_ACTIONS = {"list", "add", "grow", "format", "remove"}
      DISK_NAME    = /\A[a-z][a-z0-9]{0,11}\z/

      def self.vm_disk(argv : Array(String)) : VMDisk
        size = nil
        yes = false
        json = false
        banner = "vm disk list <vm> | add <vm> <disk> --size SIZE | grow <vm> <disk> --size SIZE | format <vm> <disk> | remove <vm> <disk> [--yes]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--size SIZE", "size of the disk in whole gigabytes, like 50G") { |value| size = Size.disk_gb(value) }
          parser.on("--yes", "with remove, skip typing the disk name to confirm") { yes = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        action = parsed.positional.first? || raise UsageError.new("usage: hotdish #{banner}")
        raise UsageError.new("usage: hotdish #{banner}") unless DISK_ACTIONS.includes?(action)
        if action == "list"
          _, vm = exactly(parsed, 2, banner)
          raise UsageError.new("--size only goes with add and grow") if size
          return VMDisk.new(action, vm_name!(vm), nil, nil, yes, json)
        end
        _, vm, disk = exactly(parsed, 3, banner)
        raise UsageError.new("#{disk} isn't a valid disk name. use 1 to 12 lowercase letters and numbers, and start with a letter") unless DISK_NAME.matches?(disk)
        if action.in?("add", "grow")
          raise UsageError.new("#{action} needs --size, like --size 50G") unless size
        elsif size
          raise UsageError.new("--size only goes with add and grow")
        end
        raise UsageError.new("--yes is only for remove") if yes && action != "remove"
        VMDisk.new(action, vm_name!(vm), disk, size, yes, json)
      end

      RESCUE_ACTIONS = {"enter", "boot", "leave", "show"}

      def self.vm_rescue(argv : Array(String)) : VMRescue
        stop = false
        wait = false
        json = false
        banner = "vm rescue enter|boot|leave|show <name> [--stop] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--stop", "with enter, shut the vm down first if it's running") { stop = true }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        action, name = exactly(parsed, 2, banner)
        raise UsageError.new("usage: hotdish #{banner}") unless RESCUE_ACTIONS.includes?(action)
        raise UsageError.new("--stop only goes with enter") if stop && action != "enter"
        VMRescue.new(action, vm_name!(name), stop, wait, json)
      end

      def self.backup_now(argv : Array(String)) : BackupNow
        wait = false
        json = false
        banner = "backup now <vm-name> [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        BackupNow.new(vm_name!(exactly(parsed, 1, banner).first), wait, json)
      end

      def self.backup_list(argv : Array(String)) : BackupList
        json = false
        banner = "backup list <vm-name> [--json]"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        BackupList.new(vm_name!(exactly(parsed, 1, banner).first), json)
      end

      def self.backup_restore(argv : Array(String)) : BackupRestore
        as_name = nil
        in_place = false
        confirm = nil
        wait = false
        json = false
        host = nil
        address = nil
        banner = "backup restore <backup-id> --as <new-name> [--host <host>] [--address <ip>] | backup restore <backup-id> --in-place [--confirm <vm-name>] [--wait] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--as NAME", "restore into a new vm with this name") { |value| as_name = vm_name!(value) }
          parser.on("--host HOST", "with --as, the host to restore onto, by name or id (default: the host the backup came from)") { |value| host = value }
          parser.on("--address IP", "with --as, the address for the new vm (default: the next free one)") { |value| address = value }
          parser.on("--in-place", "overwrite the vm's current disk with this backup") { in_place = true }
          parser.on("--confirm NAME", "name of the vm you're restoring over, so nothing asks you to type it") { |value| confirm = value }
          parser.on("--wait", "stay and show progress until the job finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        raw = exactly(parsed, 1, banner).first
        id = raw.to_i64?
        raise UsageError.new("#{raw} isn't a backup id, use the number from hotdish backup list") unless id && id > 0
        raise UsageError.new("choose a restore: --as <new-name> makes a new vm, --in-place overwrites the existing vm's disk") unless as_name || in_place
        raise UsageError.new("pick one: --as <new-name> or --in-place, not both") if as_name && in_place
        raise UsageError.new("--confirm only goes with --in-place") if confirm && !in_place
        raise UsageError.new("--host and --address only go with --as") if in_place && (host || address)
        BackupRestore.new(id, as_name, in_place, confirm, wait, json, host, address)
      end

      WEEKDAY_NAMES = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

      def self.snapshot_schedule(argv : Array(String), defaults : Bool) : SnapshotSchedule
        changes = {} of String => String
        reset = false
        json = false
        flags = "[--frequency off|hourly|daily|weekly] [--day sun-sat] [--hour 0-23] [--minute 0-59] [--running-only yes|no] [--keep 1-5] [--max-age-days N] [--max-gb N] [--json]"
        banner = defaults ? "snapshot defaults #{flags}" : "snapshot schedule <vm-name> #{flags} [--reset]"
        clear = defaults ? "" : ", or default to follow the defaults"
        parsed = scan(argv, banner) do |parser|
          parser.on("--frequency WHEN", "how often: off, hourly, daily or weekly#{clear}") { |value| changes["frequency"] = value.downcase }
          parser.on("--day DAY", "weekly only: sun to sat or 0 to 6#{clear}") { |value| changes["weekday"] = weekday!(value) }
          parser.on("--hour HOUR", "daily and weekly: hour 0 to 23 in the panel's local time#{clear}") { |value| changes["hour"] = value }
          parser.on("--minute MINUTE", "minute past the hour, 0 to 59#{clear}") { |value| changes["minute"] = value }
          parser.on("--running-only YES_OR_NO", "only snapshot while the vm is running, yes or no#{clear}") { |value| changes["running_only"] = value.downcase }
          parser.on("--keep N", "how many automatic snapshots to keep, 1 to 5#{clear}") { |value| changes["keep"] = value }
          parser.on("--max-age-days N", "delete automatic snapshots older than this many days, 0 for no age limit#{clear}") { |value| changes["max_age_days"] = value }
          parser.on("--max-gb N", "most disk space all of a vm's snapshots may use, in GB, 0 for no limit#{clear}") { |value| changes["max_gb"] = value }
          parser.on("--reset", "drop this vm's own schedule and follow the defaults") { reset = true } unless defaults
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = nil
        if defaults
          exactly(parsed, 0, banner)
        else
          name = vm_name!(exactly(parsed, 1, banner).first)
        end
        raise UsageError.new("--reset can't be combined with other changes") if reset && !changes.empty?
        SnapshotSchedule.new(name, changes, reset, json)
      end

      def self.weekday!(value : String) : String
        text = value.downcase
        return text if text == "default"
        index = WEEKDAY_NAMES.index { |day| text.starts_with?(day) } || text.to_i?
        raise UsageError.new("--day takes sun to sat or 0 to 6") unless index && (0..6).includes?(index)
        index.to_s
      end

      def self.ip_list(argv : Array(String)) : IPList
        json = false
        banner = "ip list [--json]"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        exactly(parsed, 0, banner)
        IPList.new(json)
      end

      def self.host_list(argv : Array(String)) : HostList
        json = false
        banner = "host list [--json]"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        exactly(parsed, 0, banner)
        HostList.new(json)
      end

      def self.host_check(argv : Array(String)) : HostCheck
        json = false
        banner = "host check <name> [--json]"
        parsed = scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        HostCheck.new(exactly(parsed, 1, banner).first, json)
      end

      def self.host_set(argv : Array(String)) : HostSet
        new_vms = nil
        return_memory = nil
        cpu_mode = nil
        json = false
        banner = "host set <name> [--new-vms on|off] [--return-memory on|off] [--cpu-model host-model|host-passthrough|default] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--new-vms ON_OR_OFF", "on or off: whether the panel puts new vms on this host") { |value| new_vms = on_off!(value, "new-vms") }
          parser.on("--return-memory ON_OR_OFF", "on or off: whether new vms on this host give freed memory back to it") { |value| return_memory = on_off!(value, "return-memory") }
          parser.on("--cpu-model MODE", "host-model, host-passthrough, or default to follow the defaults page, for new vms on this host") do |value|
            raise UsageError.new("--cpu-model takes host-model, host-passthrough or default") unless CPU_MODE_NAMES.includes?(value) || value == "default"
            cpu_mode = value
          end
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = exactly(parsed, 1, banner).first
        raise UsageError.new("say what to change, like --new-vms off") if new_vms.nil? && return_memory.nil? && cpu_mode.nil?
        HostSet.new(name, new_vms, return_memory, cpu_mode, json)
      end

      def self.host_join_command(argv : Array(String)) : HostJoinCommand
        name = nil
        tailscale = true
        bridge = false
        json = false
        banner = "host join-command [--name NAME] [--no-tailscale] [--bridge] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--name NAME", "what the host is called in the panel, the host's own name if left out") { |value| name = value }
          parser.on("--no-tailscale", "the host connects to the panel's public address instead of over tailscale") { tailscale = false }
          parser.on("--bridge", "create a network bridge if the host has none") { bridge = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        exactly(parsed, 0, banner)
        HostJoinCommand.new(name, tailscale, bridge, json)
      end

      def self.audit(argv : Array(String)) : Audit
        since = "24h"
        limit = nil
        json = false
        banner = "audit [--since 24h] [--limit N] [--json]"
        parsed = scan(argv, banner) do |parser|
          parser.on("--since SPAN", "how far back to look, like 30m, 24h, 7d or 2w") do |value|
            raise UsageError.new("--since takes a span like 30m, 24h, 7d or 2w") unless SINCE_PATTERN.matches?(value)
            since = value
          end
          parser.on("--limit N", "most entries to print") { |value| limit = int!(value, "limit") }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        exactly(parsed, 0, banner)
        Audit.new(since, limit, json)
      end
    end
  end
end
