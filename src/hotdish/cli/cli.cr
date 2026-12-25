require "../core"
require "./errors"
require "./args"
require "./client"
require "./privilege"
require "./client_commands"
require "./media_commands"
require "./image_commands"
require "./server_commands"
require "file_utils"
require "random/secure"
require "../remote/installer/files"

module Hotdish
  module CLI
    USAGE = <<-TEXT
      usage: hotdish <command> [options]

      on the panel or a host
        serve --role all|panel|agent [--host-driver local|fake] [--config path]
        admin create|passwd|reset-2fa [username] [--password-stdin]
        admin reset-backup-key [--yes]
        agent enroll --token-stdin --panel <url>
        agent repoint <panel-url>
        agent make-bridge [--existing]
        export --out hotdish.tar.age
        import <export-file> | import <database-file> --recovery-kit <file> | import --from-s3 --recovery-kit <file>
        setting set <key> [value]
        doctor
        upgrade [--check] [--version vX.Y.Z] [--allow-downgrade]
        uninstall [--keep-bridge] [--delete-vms] [--yes]
        version

      against a panel's api
        login <panel-url>
        vm list|create|start|stop|reboot|restart|delete|resize|limits|config|dns|ip|move|exec|ssh|console|password|rescue|disk|eject
        os list|enable|disable|default
        image list|download|refresh|delete|custom
        iso list|add|virtio|upload|delete
        provision <name> ...
        backup now|list|restore
        snapshot schedule <vm>|defaults
        ip list
        host list|check|set|join-command
        audit --since 24h

      commands in that second group take --json, and the ones that start a job take --wait.
      run any command with -h for its options.
      TEXT

    def self.run(argv : Array(String)) : Nil
      exit(execute(argv))
    end

    def self.execute(argv : Array(String)) : Int32
      command = argv.first?
      rest = argv[1..]? || [] of String
      dispatch(command, rest)
    rescue error : HelpRequested
      puts error.message
      0
    rescue error : UsageError
      STDERR.puts error.message
      2
    rescue error : ApiError | ConnectionError | Failure
      STDERR.puts error.message
      1
    rescue error : Exception
      STDERR.puts "hotdish: #{error.message}"
      1
    end

    def self.dispatch(command : String?, rest : Array(String)) : Int32
      case command
      when nil, "help", "-h", "--help"
        puts USAGE
        command.nil? ? 2 : 0
      when "version", "-v", "--version"
        puts VERSION
        0
      when "uninstall"
        uninstall(rest)
      when "serve", "admin", "export", "import", "setting", "doctor", "upgrade", "agent"
        local_command(command, rest)
      when "login", "provision", "vm", "backup", "snapshot", "ip", "host", "audit", "os", "image", "iso"
        client_command(command, rest)
      else
        raise UsageError.new("there's no command called #{command}, run hotdish help")
      end
    end

    def self.uninstall(rest : Array(String)) : Int32
      dir = File.join(Dir.tempdir, "hotdish-uninstall-#{Random::Secure.hex(6)}")
      Dir.mkdir(dir, 0o700)
      script = File.join(dir, "uninstall.sh")
      File.write(script, Remote::Installer::Files.read("uninstall.sh"))
      status = Process.run("bash", [script] + rest, input: Process::Redirect::Inherit, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      FileUtils.rm_rf(dir)
      status.exit_code
    end

    def self.local_command(command : String, rest : Array(String)) : Int32
      case command
      when "serve"
        options = Args.serve(rest)
        Privilege.refuse_root("serve")
        ServerCommands.serve(options)
      when "admin"
        options = Args.admin(rest)
        Privilege.run_as_hotdish("admin", rest)
        ServerCommands.admin(options)
      when "export"
        options = Args.export(rest)
        Privilege.run_as_hotdish("export", rest)
        ServerCommands.export(options)
      when "import"
        options = Args.import(rest)
        Privilege.run_as_hotdish("import", rest)
        ServerCommands.import(options)
      when "setting"
        options = Args.setting(rest)
        Privilege.run_as_hotdish("setting", rest)
        ServerCommands.setting(options)
      when "doctor"
        Args.doctor(rest)
        Privilege.run_as_hotdish("doctor", rest)
        ServerCommands.doctor
      when "upgrade"
        ServerCommands.upgrade(Args.upgrade(rest))
      else
        agent(rest)
      end
    end

    def self.client_command(command : String, rest : Array(String)) : Int32
      case command
      when "login"     then ClientCommands.login(Args.login(rest))
      when "provision" then ClientCommands.vm_create(Args.vm_create(rest))
      when "vm"        then vm(rest)
      when "backup"    then backup(rest)
      when "snapshot"  then snapshot(rest)
      when "ip"        then ip(rest)
      when "host"      then host(rest)
      when "os"        then ImageCommands.os(rest)
      when "image"     then ImageCommands.image(rest)
      when "iso"       then MediaCommands.iso(rest)
      else
        ClientCommands.audit(Args.audit(rest))
      end
    end

    def self.agent(rest : Array(String)) : Int32
      if rest.first? == "repoint"
        return ServerCommands.repoint(Args.repoint(rest[1..]))
      end
      if rest.first? == "make-bridge"
        return ServerCommands.make_bridge(Args.make_bridge(rest[1..]))
      end
      raise UsageError.new("usage: hotdish agent enroll --token-stdin --panel <url> | hotdish agent repoint <panel-url> | hotdish agent make-bridge [--existing]") unless rest.first? == "enroll"
      options = Args.enroll(rest[1..])
      Privilege.run_as_hotdish("agent", rest)
      ServerCommands.enroll(options)
    end

    def self.vm(rest : Array(String)) : Int32
      sub = rest.first?
      args = rest[1..]? || [] of String
      case sub
      when "list"                              then ClientCommands.vm_list(Args.vm_list(args))
      when "create"                            then ClientCommands.vm_create(Args.vm_create(args))
      when "start", "stop", "reboot", "delete" then ClientCommands.vm_power(Args.vm_power(sub.to_s, args))
      when "resize"                            then ClientCommands.vm_resize(Args.vm_resize(args))
      when "ip"                                then ClientCommands.vm_ip(Args.vm_ip(args))
      when "move"                              then ClientCommands.vm_move(Args.vm_move(args))
      when "limits"                            then ClientCommands.vm_limits(Args.vm_limits(args))
      when "config"                            then ClientCommands.vm_config(Args.vm_config(args))
      when "dns"                               then ClientCommands.vm_dns(Args.vm_dns(args))
      when "restart"                           then ClientCommands.vm_restart(Args.vm_restart(args))
      when "exec"                              then ClientCommands.vm_exec(Args.vm_exec(args))
      when "ssh"                               then ClientCommands.vm_ssh(Args.vm_session("ssh", args))
      when "console"                           then ClientCommands.vm_console(Args.vm_session("console", args))
      when "password"                          then ClientCommands.vm_password(Args.vm_password(args))
      when "rescue"                            then ClientCommands.vm_rescue(Args.vm_rescue(args))
      when "disk"                              then ClientCommands.vm_disk(Args.vm_disk(args))
      when "eject"                             then MediaCommands.vm_eject(args)
      else
        raise UsageError.new("usage: hotdish vm list|create|start|stop|reboot|restart|delete|resize|limits|config|dns|ip|move|exec|ssh|console|password|rescue|disk|eject")
      end
    end

    def self.backup(rest : Array(String)) : Int32
      sub = rest.first?
      args = rest[1..]? || [] of String
      case sub
      when "now"     then ClientCommands.backup_now(Args.backup_now(args))
      when "list"    then ClientCommands.backup_list(Args.backup_list(args))
      when "restore" then ClientCommands.backup_restore(Args.backup_restore(args))
      else
        raise UsageError.new("usage: hotdish backup now|list|restore")
      end
    end

    def self.snapshot(rest : Array(String)) : Int32
      args = rest[1..]? || [] of String
      case rest.first?
      when "schedule" then ClientCommands.snapshot_schedule(Args.snapshot_schedule(args, false))
      when "defaults" then ClientCommands.snapshot_defaults(Args.snapshot_schedule(args, true))
      else
        raise UsageError.new("usage: hotdish snapshot schedule <vm-name>|defaults")
      end
    end

    def self.ip(rest : Array(String)) : Int32
      raise UsageError.new("usage: hotdish ip list") unless rest.first? == "list"
      ClientCommands.ip_list(Args.ip_list(rest[1..]))
    end

    def self.host(rest : Array(String)) : Int32
      case rest.first?
      when "list"         then ClientCommands.host_list(Args.host_list(rest[1..]))
      when "check"        then ClientCommands.host_check(Args.host_check(rest[1..]))
      when "set"          then ClientCommands.host_set(Args.host_set(rest[1..]))
      when "join-command" then ClientCommands.host_join_command(Args.host_join_command(rest[1..]))
      else
        raise UsageError.new("usage: hotdish host list|check|set|join-command")
      end
    end
  end
end
