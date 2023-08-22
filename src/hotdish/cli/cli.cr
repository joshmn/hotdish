require "../core"
require "./errors"
require "./args"
require "./client"
require "./client_commands"
require "./server_commands"

module Hotdish
  module CLI
    USAGE = <<-TEXT
      usage: hotdish <command> [options]

      on the panel or a host
        serve --role all|controller|agent [--host-driver local|fake] [--config path]
        admin create|passwd [username] [--password-stdin]
        agent enroll <token> --panel <url>
        export --out hotdish.tar.age
        import <file> | import --from-s3 --recovery-kit <file>
        setting set <key> <value>
        doctor
        upgrade [--check] [--version vX.Y.Z]
        version

      against a panel's api
        login <panel-url>
        vm list|create|start|stop|reboot|delete|resize|ip|exec|ssh|console
        provision <name> ...
        backup now|list|restore
        ip list
        host list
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
      when "serve"     then ServerCommands.serve(Args.serve(rest))
      when "admin"     then ServerCommands.admin(Args.admin(rest))
      when "export"    then ServerCommands.export(Args.export(rest))
      when "doctor"    then ServerCommands.doctor
      when "upgrade"   then ServerCommands.upgrade(Args.upgrade(rest))
      when "login"     then ClientCommands.login(Args.login(rest))
      when "provision" then ClientCommands.vm_create(Args.vm_create(rest))
      when "agent"     then agent(rest)
      when "vm"        then vm(rest)
      when "backup"    then backup(rest)
      when "ip"        then ip(rest)
      when "host"      then host(rest)
      when "audit"     then ClientCommands.audit(Args.audit(rest))
      else
        raise UsageError.new("there's no command called #{command}, run hotdish help")
      end
    end

    def self.agent(rest : Array(String)) : Int32
      raise UsageError.new("usage: hotdish agent enroll <token> --panel <url>") unless rest.first? == "enroll"
      ServerCommands.enroll(Args.enroll(rest[1..]))
    end

    def self.vm(rest : Array(String)) : Int32
      sub = rest.first?
      args = rest[1..]? || [] of String
      case sub
      when "list"                              then ClientCommands.vm_list(Args.vm_list(args))
      when "create"                            then ClientCommands.vm_create(Args.vm_create(args))
      when "start", "stop", "reboot", "delete" then ClientCommands.vm_power(Args.vm_power(sub.not_nil!, args))
      when "resize"                            then ClientCommands.vm_resize(Args.vm_resize(args))
      when "ip"                                then ClientCommands.vm_ip(Args.vm_ip(args))
      when "exec"                              then ClientCommands.vm_exec(Args.vm_exec(args))
      when "ssh"                               then ClientCommands.vm_ssh(Args.vm_session("ssh", args))
      when "console"                           then ClientCommands.vm_console(Args.vm_session("console", args))
      else
        raise UsageError.new("usage: hotdish vm list|create|start|stop|reboot|delete|resize|ip|exec|ssh|console")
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

    def self.ip(rest : Array(String)) : Int32
      raise UsageError.new("usage: hotdish ip list") unless rest.first? == "list"
      ClientCommands.ip_list(Args.ip_list(rest[1..]))
    end

    def self.host(rest : Array(String)) : Int32
      raise UsageError.new("usage: hotdish host list") unless rest.first? == "list"
      ClientCommands.host_list(Args.host_list(rest[1..]))
    end
  end
end
