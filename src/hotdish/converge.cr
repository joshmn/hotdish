require "./paths"
require "./shell"
require "./version"

module Hotdish
  module Converge
    Log = ::Log.for("hotdish.converge")

    def self.marker : String
      File.join(Paths.root, "host", "converged-version")
    end

    def self.due? : Bool
      (File.read(marker).strip rescue "") != VERSION
    end

    def self.run_once(keep_tailscale_ssh : Bool = false) : Bool
      return false unless due?
      return false unless File.exists?(Paths.helper)
      before = keep_tailscale_ssh ? tailscale_ssh : nil
      result = Shell.run("sudo", ["-n", Paths.helper, "converge"], timeout: 2.minutes)
      if result.success?
        result.stdout.each_line { |line| Log.info { line } unless line.strip.empty? || line.strip == "converged" }
        restore_tailscale_ssh if before == "off" && tailscale_ssh == "on"
        File.write(marker, VERSION)
        true
      else
        Log.warn { "the post-update steps failed: #{(result.stderr.presence || result.stdout).strip}" }
        false
      end
    rescue error
      Log.warn(exception: error) { "the post-update steps failed" }
      false
    end

    def self.tailscale_ssh : String?
      result = Shell.run("sudo", ["-n", Paths.helper, "tailscale-ssh", "status"], timeout: 30.seconds)
      result.success? ? result.stdout.strip : nil
    end

    def self.restore_tailscale_ssh : Nil
      result = Shell.run("sudo", ["-n", Paths.helper, "tailscale-ssh", "off"], timeout: 30.seconds)
      if result.success?
        Log.info { "turned tailscale ssh back off, an update step had switched it on" }
      else
        Log.warn { "an update step turned tailscale ssh on and couldn't turn it back off: #{result.stderr.strip}" }
      end
    end
  end
end
