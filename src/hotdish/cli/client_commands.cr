require "./commands/login"
require "./commands/vm_list"
require "./commands/vm_create"
require "./commands/vm_password"
require "./commands/vm_power"
require "./commands/vm_resize"
require "./commands/vm_limits"
require "./commands/vm_config"
require "./commands/vm_dns"
require "./commands/vm_restart"
require "./commands/vm_ip"
require "./commands/vm_move"
require "./commands/vm_exec"
require "./commands/vm_ssh"
require "./commands/vm_console"
require "./commands/vm_rescue"
require "./commands/vm_disk"
require "./commands/backup_now"
require "./commands/backup_list"
require "./commands/backup_restore"
require "./commands/snapshot_schedule"
require "./commands/snapshot_defaults"
require "./commands/ip_list"
require "./commands/host_list"
require "./commands/host_check"
require "./commands/host_set"
require "./commands/host_join_command"
require "./commands/audit_list"
require "./password_input"
require "./job_output"
require "./confirmation"
require "./vm_output"

require "./args"
require "./client"
require "./credentials"
require "./prompt"
require "./rows"
require "./waiter"
require "./terminal_session"
require "../vms/password"

module Hotdish
  module CLI
    module ClientCommands
      def self.client : Client
        credentials = Credentials.resolve
        STDERR.puts "warning: other users can read #{Credentials.path}, run chmod 600 on it" if Credentials.insecure?
        Client.new(credentials.url, credentials.token)
      end

      def self.login(options : Args::Login) : Int32
        Commands::Login.new(options).call
      end

      def self.vm_list(options : Args::VMList) : Int32
        Commands::VmList.new(options).call
      end

      def self.vm_create(options : Args::VMCreate) : Int32
        Commands::VmCreate.new(options).call
      end

      def self.vm_password(options : Args::VMPassword) : Int32
        Commands::VmPassword.new(options).call
      end

      def self.password_body(source : String) : Hash(String, JSON::Any)
        PasswordInput.new.password_body(source)
      end

      def self.prompt_password : String
        PasswordInput.new.prompt_password
      end

      def self.vm_power(options : Args::VMPower) : Int32
        Commands::VmPower.new(options).call
      end

      def self.vm_resize(options : Args::VMResize) : Int32
        Commands::VmResize.new(options).call
      end

      def self.vm_limits(options : Args::VMLimits) : Int32
        Commands::VmLimits.new(options).call
      end

      def self.vm_config(options : Args::VMConfig) : Int32
        Commands::VmConfig.new(options).call
      end

      def self.vm_dns(options : Args::VMDns) : Int32
        Commands::VmDns.new(options).call
      end

      def self.vm_restart(options : Args::VMRestart) : Int32
        Commands::VmRestart.new(options).call
      end

      def self.vm_ip(options : Args::VMIP) : Int32
        Commands::VmIp.new(options).call
      end

      def self.vm_move(options : Args::VMMove) : Int32
        Commands::VmMove.new(options).call
      end

      def self.confirm_move(options : Args::VMMove) : Nil
        Confirmation.new.confirm_move(options)
      end

      def self.vm_exec(options : Args::VMExec) : Int32
        Commands::VmExec.new(options).call
      end

      def self.exec_exit_code(response : JSON::Any, raw : Bool) : Int32
        VmOutput.new.exec_exit_code(response, raw)
      end

      def self.vm_ssh(options : Args::VMSession) : Int32
        Commands::VmSsh.new(options).call
      end

      def self.vm_console(options : Args::VMSession) : Int32
        Commands::VmConsole.new(options).call
      end

      def self.vm_rescue(options : Args::VMRescue) : Int32
        Commands::VmRescue.new(options).call
      end

      def self.vm_disk(options : Args::VMDisk) : Int32
        Commands::VmDisk.new(options).call
      end

      def self.disks_text(name : String, json : JSON::Any) : String
        VmOutput.new.disks_text(name, json)
      end

      def self.rescue_text(name : String, json : JSON::Any) : String
        VmOutput.new.rescue_text(name, json)
      end

      def self.backup_now(options : Args::BackupNow) : Int32
        Commands::BackupNow.new(options).call
      end

      def self.backup_list(options : Args::BackupList) : Int32
        Commands::BackupList.new(options).call
      end

      def self.backup_restore(options : Args::BackupRestore) : Int32
        Commands::BackupRestore.new(options).call
      end

      def self.ask_vm_name : String
        Confirmation.new.ask_vm_name
      end

      def self.snapshot_schedule(options : Args::SnapshotSchedule) : Int32
        Commands::SnapshotSchedule.new(options).call
      end

      def self.snapshot_defaults(options : Args::SnapshotSchedule) : Int32
        Commands::SnapshotDefaults.new(options).call
      end

      def self.ip_list(options : Args::IPList) : Int32
        Commands::IpList.new(options).call
      end

      def self.host_list(options : Args::HostList) : Int32
        Commands::HostList.new(options).call
      end

      def self.host_check(options : Args::HostCheck) : Int32
        Commands::HostCheck.new(options).call
      end

      def self.host_set(options : Args::HostSet) : Int32
        Commands::HostSet.new(options).call
      end

      def self.host_join_command(options : Args::HostJoinCommand) : Int32
        Commands::HostJoinCommand.new(options).call
      end

      def self.audit(options : Args::Audit) : Int32
        Commands::AuditList.new(options).call
      end

      def self.show(json : JSON::Any, raw : Bool, & : JSON::Any -> String) : Int32
        if raw
          puts json.to_pretty_json
        else
          puts yield(json)
        end
        0
      end

      def self.job_id(response : JSON::Any) : Int64?
        JobOutput.new.job_id(response)
      end

      def self.job_result(api : Client, response : JSON::Any, wait : Bool, raw : Bool, label : String) : Int32
        JobOutput.new.job_result(api, response, wait, raw, label)
      end

      def self.confirm_delete(options : Args::VMPower) : Nil
        Confirmation.new.confirm_delete(options)
      end
    end
  end
end
