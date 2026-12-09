require "../host"
require "./helper_command"
require "./streamer"
require "./parsers"
require "../realtime/backend"
require "../realtime/root_shell"

module Hotdish
  class LocalHost < Host
    class Administration
      HELPER_TIMEOUT = HelperCommand::TIMEOUT

      def initialize(@helper : HelperCommand)
      end

      def pending_updates : HostTypes::PendingUpdates
        Parsers::Helper.pending_updates(@helper.run("pending-updates").stdout)
      end

      def apt_upgrade(reporter : Jobs::Reporter) : Nil
        reporter.phase("running apt upgrade")
        command, args = @helper.command(["apt-upgrade"])
        code = Streamer.run(command, args, reporter, cancellable: false)
        raise Error.new("apt upgrade exited with code #{code}") unless code == 0
      end

      def reboot_host : Nil
        @helper.run("reboot")
      end

      def smart : Array(HostTypes::SmartReport)
        Parsers::Helper.smart(@helper.run("smart").stdout)
      end

      def tailscale_ssh : String
        tailscale_ssh_helper("status")
      end

      def set_tailscale_ssh(on : Bool) : String
        tailscale_ssh_helper(on ? "on" : "off")
      end

      def harden(action : String) : String
        raise Error.new("#{action} isn't a hardening step") unless action.in?("apply", "confirm", "undo")
        command, args = @helper.command(["harden", action])
        result = Shell.run(command, args, timeout: 10.minutes)
        raise Error.new(result.stderr.strip.lchop("hotdish-helper: ").presence || "the hardening step didn't run") unless result.success?
        result.stdout.strip
      end

      def harden_apply(choices : HostHardening::Choices) : String
        write_hardening_options(choices)
        harden("apply")
      end

      def hardening_choices? : Bool
        true
      end

      def self.hardening_options_path : String
        File.join(Paths.host, "hardening-options")
      end

      private def write_hardening_options(choices : HostHardening::Choices) : Nil
        choices.validate!
        path = self.class.hardening_options_path
        staged = "#{path}.new"
        Dir.mkdir_p(Paths.host)
        File.delete?(staged)
        File.write(staged, choices.to_options, perm: 0o644)
        File.rename(staged, path)
      rescue error : HostHardening::ChoiceError
        raise Error.new(error.message || "those hardening choices don't work together")
      rescue error : File::Error
        raise Error.new("couldn't save the hardening choices for the helper: #{error.message}")
      end

      def vm_firewalls : String
        vm_firewalls_helper("status")
      end

      def set_vm_firewalls(on : Bool) : String
        vm_firewalls_helper(on ? "on" : "off")
      end

      private def vm_firewalls_helper(action : String) : String
        command, args = @helper.command(["vm-firewalls", action])
        result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
        raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "VM firewalls couldn't be changed") unless result.success?
        result.stdout.strip.lines.last? || ""
      end

      private def tailscale_ssh_helper(action : String) : String
        command, args = @helper.command(["tailscale-ssh", action])
        result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
        raise Error.new(result.stderr.strip.lchop("hotdish-helper: ").presence || "Tailscale SSH couldn't be changed") unless result.success?
        result.stdout.strip
      end

      def open_root_shell(cols : Int32, rows : Int32) : Realtime::Backend
        Realtime::PtyBackend.new(Realtime::RootShell.spawn(cols, rows, Realtime::RootShell.argv(@helper.sudo)))
      rescue error : Realtime::Pty::SpawnError
        raise Error.new("couldn't start a root shell: #{error.message}")
      end

      def journal(lines : Int32 = 500) : String
        count = lines.clamp(1, 10_000)
        Shell.run!("journalctl", ["-u", "hotdish", "-n", count.to_s, "--no-pager", "-o", "short-iso"], timeout: 30.seconds).stdout
      end

      def hardening(choices : HostHardening::Choices) : Array(HostTypes::HardeningCheck)
        write_hardening_options(choices)
        hardening
      end

      def hardening : Array(HostTypes::HardeningCheck)
        Parsers::Helper.hardening(@helper.run("harden-check").stdout)
      end
    end
  end
end
