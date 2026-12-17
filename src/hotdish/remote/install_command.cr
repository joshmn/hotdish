module Hotdish
  module Remote
    class InstallCommand
      def choice_flags : Array(String)
        flags = [] of String
        flags << "--no-tailscale-ssh" unless HostHardening::Policy.tailscale_ssh?
        choices = HostHardening::Policy.panel_choices
        flags << "--no-auto-updates" unless choices.updates
        flags << "--no-time-sync" unless choices.time_sync
        flags << "--no-libvirt-guests" unless choices.libvirt_guests
        flags
      end

      def as_root(username : String, argv : Array(String)) : String
        command = argv.map { |part| Process.quote_posix(part) }.join(" ")
        username == "root" ? command : "sudo -n #{command}"
      end

      def env_file(lines : Array(String)) : String
        lines.map do |line|
          key, _, value = line.partition('=')
          "#{key}=#{Process.quote_posix(value)}\n"
        end.join
      end

      def install_command(stage : String, username : String, panel_url : String, bridge : String, flags : Array(String) = [] of String) : String
        script = "set -a; . \"$1\"; set +a; shift; exec bash \"$@\""
        parts = [
          "bash", "-c", script, "hotdish-install",
          "#{stage}/env", "#{stage}/deploy/install.sh",
          "--role", "agent",
          "--binary", "#{stage}/hotdish",
          "--deploy-dir", "#{stage}/deploy",
          "--panel", panel_url,
          "--bridge", bridge,
          "--no-harden",
        ] + flags
        quoted = parts.map { |part| Process.quote_posix(part) }.join(" ")
        username == "root" ? quoted : "sudo -n #{quoted}"
      end
    end
  end
end
