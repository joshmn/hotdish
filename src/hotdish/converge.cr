require "./paths"
require "./shell"
require "./version"

module Hotdish
  module Converge
    Log = ::Log.for("hotdish.converge")

    def self.marker : String
      File.join(Paths.root, "host", "converged-version")
    end

    def self.run_once : Nil
      return if (File.read(marker).strip rescue "") == VERSION
      return unless File.exists?(Paths.helper)
      result = Shell.run("sudo", ["-n", Paths.helper, "converge"], timeout: 2.minutes)
      if result.success?
        result.stdout.each_line { |line| Log.info { line } unless line.strip.empty? || line.strip == "converged" }
        File.write(marker, VERSION)
      else
        Log.warn { "the post-update steps didn't run: #{result.stderr.strip}" }
      end
    rescue error
      Log.warn(exception: error) { "the post-update steps failed" }
    end
  end
end
