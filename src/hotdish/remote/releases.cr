require "file_utils"
require "../paths"
require "../settings"
require "./agent/upgrade"

module Hotdish
  module Remote
    module Releases
      Log   = ::Log.for("hotdish.releases")
      NAMES = Set{
        "hotdish-linux-amd64", "hotdish-linux-amd64.minisig",
        "hotdish-linux-arm64", "hotdish-linux-arm64.minisig",
        "hotdish-deploy.tar.gz", "hotdish-deploy.tar.gz.minisig",
      }
      TAG = /\Av\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?\z/
      @@lock = Mutex.new

      def self.dir : String
        File.join(Paths.controller, "releases")
      end

      def self.token : String?
        from_settings = (Settings.secret("github.token") rescue nil).try(&.strip).presence
        return from_settings if from_settings
        path = File.join(Paths.etc, "github-token")
        File.exists?(path) ? File.read(path).strip.presence : nil
      end

      def self.valid?(tag : String, name : String) : Bool
        TAG.matches?(tag) && NAMES.includes?(name)
      end

      def self.fetch(tag : String, name : String) : String
        raise Error.new("that isn't a release file Hot Dish serves") unless valid?(tag, name)
        @@lock.synchronize do
          folder = File.join(dir, tag)
          path = File.join(folder, name)
          return path if File.exists?(path) && File.size(path) > 0
          secret = token || raise Error.new("Hot Dish has no GitHub token to fetch that release with. Add one under Integrations, then Updates")
          source = Agent::Upgrade::GitHubSource.new(secret)
          asset = source.find(tag, [name])[name]
          Dir.mkdir_p(folder, 0o750)
          partial = "#{path}.part"
          limit = name.ends_with?(".minisig") ? Agent::Upgrade::MAX_SIGNATURE : Agent::Upgrade::MAX_BINARY
          begin
            File.open(partial, "w", perm: 0o640) { |file| source.download(asset, file, limit, Time.instant + Agent::Upgrade::DEADLINE) }
            File.rename(partial, path)
          rescue error
            File.delete?(partial)
            raise error
          end
          Log.info { "downloaded #{name} for #{tag}" }
          prune(tag)
          path
        end
      end

      def self.prune(keep : String) : Nil
        Dir.children(dir).each do |child|
          next if child == keep
          FileUtils.rm_rf(File.join(dir, child)) if File.info(File.join(dir, child)).modification_time < 30.days.ago
        end
      rescue File::Error
      end
    end
  end
end
