require "./backups"
require "./job_info"

module Hotdish
  module Backups
    module Virsh
      ENVIRONMENT = {"LIBVIRT_DEFAULT_URI" => ENV.fetch("LIBVIRT_DEFAULT_URI", "qemu:///system")}

      QUICK          = 30.seconds
      SLOW           = 60.seconds
      FREEZE_TIMEOUT = 30.seconds
      THAW_TIMEOUT   = 30.seconds
      BEGIN_TIMEOUT  = 60.seconds
      THAW_ATTEMPTS  = 3

      def self.run(args : Array(String), timeout : Time::Span = QUICK) : Shell::Result
        Shell.run("virsh", args, env: ENVIRONMENT, timeout: timeout)
      end

      def self.run!(args : Array(String), timeout : Time::Span = QUICK) : Shell::Result
        Shell.run!("virsh", args, env: ENVIRONMENT, timeout: timeout)
      end

      def self.state(name : String) : String?
        result = run(["domstate", name])
        result.success? ? result.stdout.strip : nil
      end

      def self.exists?(name : String) : Bool
        run(["dominfo", name]).success?
      end

      def self.live?(name : String) : Bool
        case state(name)
        when "running", "paused", "idle", "blocked", "in shutdown" then true
        else                                                            false
        end
      end

      def self.shut_off?(name : String) : Bool
        state(name) == "shut off"
      end

      def self.dumpxml(name : String) : String
        run!(["dumpxml", name]).stdout
      end

      def self.freeze(name : String, reporter : Jobs::Reporter) : Bool
        result = run(["domfsfreeze", name], FREEZE_TIMEOUT)
        if result.success?
          reporter.log("froze guest filesystems")
          return true
        end
        detail = result.stderr.strip
        if detail.matches?(/not connected|not configured|is not running/i)
          reporter.log("guest agent isn't connected, so the backup will be crash consistent")
          false
        else
          reporter.log("freeze didn't finish cleanly (#{detail.lines.last? || "no output"}), thawing to be safe and carrying on")
          true
        end
      end

      def self.thaw(name : String, reporter : Jobs::Reporter) : Bool
        THAW_ATTEMPTS.times do |attempt|
          result = run(["domfsthaw", name], THAW_TIMEOUT)
          if result.success?
            reporter.log("thawed guest filesystems")
            return true
          end
          reporter.log("thaw attempt #{attempt + 1} of #{THAW_ATTEMPTS} failed: #{result.stderr.strip.lines.last? || "no output"}")
          sleep Tools.thaw_retry_delay if attempt < THAW_ATTEMPTS - 1
        end
        false
      end

      def self.backup_begin(name : String, xml_path : String) : Nil
        run!(["backup-begin", name, "--backupxml", xml_path], BEGIN_TIMEOUT)
      end

      def self.job_info(name : String, completed : Bool = false) : JobInfo?
        args = ["domjobinfo", name]
        args.concat(["--completed", "--keep-completed", "--anystats"]) if completed
        result = run(args)
        result.success? ? JobInfo.parse(result.stdout) : nil
      end

      def self.job_abort(name : String) : Nil
        run(["domjobabort", name])
      end

      def self.capacity(name : String, target : String) : Int64
        result = run!(["domblkinfo", name, target])
        line = result.stdout.lines.find(&.starts_with?("Capacity:"))
        value = line.try { |text| text.split(':', 2)[1].strip.to_i64? }
        value || raise Error.new("couldn't read the disk size of #{name}")
      end

      def self.start(name : String) : Nil
        run!(["start", name], SLOW)
      end

      def self.shutdown(name : String) : Nil
        run(["shutdown", name])
      end

      def self.destroy(name : String) : Nil
        run(["destroy", name], SLOW)
      end

      def self.undefine(name : String) : Nil
        run(["undefine", name, "--nvram"], SLOW)
      end

      def self.define(xml_path : String) : Nil
        run!(["define", xml_path])
      end

      def self.autostart(name : String) : Nil
        run(["autostart", name])
      end

      def self.agent_ping(name : String) : Bool
        run(["qemu-agent-command", name, %({"execute":"guest-ping"}), "--timeout", "5"], 15.seconds).success?
      end

      def self.network_exists?(name : String) : Bool
        run(["net-info", name]).success?
      end

      def self.network_active?(name : String) : Bool
        run(["net-info", name]).stdout.matches?(/^Active:\s+yes/m)
      end
    end
  end
end
