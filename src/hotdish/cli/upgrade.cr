require "../files"
require "http/client"
require "json"
require "digest/sha256"
require "../paths"
require "../shell"
require "../version"
require "../config"
require "./errors"
require "./args"

module Hotdish
  module CLI
    module Upgrade
      MINISIGN_PUBLIC_KEY = "RWQ_REPLACE_WITH_YOUR_MINISIGN_PUBLIC_KEY"
      REPOSITORY          = "joshmn/hotdish"
      API                 = "https://api.github.com"

      record Asset, id : Int64, name : String
      record Assets, tag : String, binary : Asset, signature : Asset, sums : Asset

      def self.arch : String
        {% if flag?(:aarch64) %}
          "arm64"
        {% else %}
          "amd64"
        {% end %}
      end

      def self.binary_name(arch : String = self.arch) : String
        "hotdish-linux-#{arch}"
      end

      def self.pick_assets(release : JSON::Any, arch : String = self.arch) : Assets
        tag = release["tag_name"]?.try(&.as_s?) || raise Failure.new("the release has no tag")
        list = release["assets"]?.try(&.as_a?) || [] of JSON::Any
        assets = list.compact_map do |entry|
          id = entry["id"]?.try(&.as_i64?)
          name = entry["name"]?.try(&.as_s?)
          Asset.new(id, name) if id && name
        end
        find = ->(name : String) { assets.find { |asset| asset.name == name } || raise Failure.new("release #{tag} has no #{name} asset") }
        Assets.new(tag, find.call(binary_name(arch)), find.call("#{binary_name(arch)}.minisig"), find.call("SHA256SUMS"))
      end

      def self.checksum_for(sums : String, name : String) : String?
        sums.each_line do |line|
          parts = line.strip.split(/\s+/, 2)
          next unless parts.size == 2
          return parts[0].downcase if parts[1].lchop('*') == name
        end
        nil
      end

      def self.same_version?(tag : String) : Bool
        tag.lchop('v') == VERSION
      end

      def self.github_token(flag : String?) : String
        value = flag || ENV["GITHUB_TOKEN"]?
        value ||= File.read(File.join(Paths.etc, "github-token")).strip if File.exists?(File.join(Paths.etc, "github-token"))
        raise Failure.new("no github token, pass --github-token, set GITHUB_TOKEN or put one in #{File.join(Paths.etc, "github-token")}") if value.nil? || value.empty?
        value
      end

      def self.run(options : Args::Upgrade) : Int32
        token = github_token(options.github_token)
        release = fetch_release(token, options.version)
        assets = pick_assets(release)
        if same_version?(assets.tag) && !options.force
          puts "already on #{assets.tag}"
          return 0
        end
        if options.check
          puts "#{assets.tag} is available, you're running #{VERSION}"
          return 0
        end
        raise Failure.new("upgrade needs root, run it with sudo") unless LibC.getuid == 0
        raise Failure.new("the pinned minisign public key is still the placeholder, build the release with your real key in src/hotdish/cli/upgrade.cr") if MINISIGN_PUBLIC_KEY.starts_with?("RWQ_REPLACE")
        raise Failure.new("minisign isn't installed, apt install minisign") unless Process.find_executable("minisign")
        target = Process.executable_path || "/usr/local/bin/hotdish"
        staging = "#{target}.new"
        signature_path = "#{staging}.minisig"
        begin
          puts "downloading #{assets.binary.name} #{assets.tag}"
          File.open(staging, "w", perm: 0o755) { |file| download(token, assets.binary, file) }
          File.open(signature_path, "w", perm: 0o600) { |file| download(token, assets.signature, file) }
          sums = String.build { |io| download(token, assets.sums, io) }
          verify_checksum(staging, sums, assets.binary.name)
          puts "checksum ok"
          verify_signature(staging, signature_path)
          puts "signature ok"
          File.chmod(staging, 0o755)
          File.rename(staging, target)
        ensure
          Hotdish.delete_file?(staging)
          Hotdish.delete_file?(signature_path)
        end
        puts "installed #{assets.tag} at #{target}"
        restart
        0
      end

      def self.verify_checksum(path : String, sums : String, name : String) : Nil
        expected = checksum_for(sums, name) || raise Failure.new("SHA256SUMS doesn't list #{name}")
        actual = Digest::SHA256.new.file(path).final.hexstring
        raise Failure.new("checksum mismatch for #{name}, not installing") unless actual == expected
      end

      def self.verify_signature(path : String, signature : String) : Nil
        result = Shell.run("minisign", ["-V", "-q", "-m", path, "-x", signature, "-P", MINISIGN_PUBLIC_KEY])
        raise Failure.new("signature check failed, not installing: #{result.stderr.strip}") unless result.success?
      end

      def self.restart : Nil
        result = Shell.run("systemctl", ["restart", "hotdish"])
        if result.success?
          puts "restarted hotdish"
        else
          puts "couldn't restart the service (#{result.stderr.strip}), restart hotdish yourself"
        end
      end

      def self.fetch_release(token : String, tag : String?) : JSON::Any
        path = tag ? "/repos/#{REPOSITORY}/releases/tags/#{tag}" : "/repos/#{REPOSITORY}/releases/latest"
        headers = github_headers(token)
        headers["Accept"] = "application/vnd.github+json"
        response = HTTP::Client.get("#{API}#{path}", headers)
        unless response.success?
          hint = response.status_code.in?(401, 403, 404) ? " (is the token allowed to read the private repo?)" : ""
          raise Failure.new("github answered #{response.status_code} for #{path}#{hint}")
        end
        JSON.parse(response.body)
      end

      def self.download(token : String, asset : Asset, io : IO) : Nil
        headers = github_headers(token)
        headers["Accept"] = "application/octet-stream"
        url = "#{API}/repos/#{REPOSITORY}/releases/assets/#{asset.id}"
        5.times do
          uri = URI.parse(url)
          redirect = nil
          HTTP::Client.get(uri, headers) do |response|
            if response.status.redirection?
              redirect = response.headers["Location"]?
            elsif response.success?
              IO.copy(response.body_io, io)
              return
            else
              raise Failure.new("github answered #{response.status_code} downloading #{asset.name}")
            end
          end
          url = redirect || raise Failure.new("github redirected without a location")
          headers.delete("Authorization")
        end
        raise Failure.new("too many redirects while downloading #{asset.name}")
      end

      private def self.github_headers(token : String) : HTTP::Headers
        headers = HTTP::Headers.new
        headers["Authorization"] = "Bearer #{token}"
        headers["User-Agent"] = "hotdish-upgrade"
        headers["X-GitHub-Api-Version"] = "2022-11-28"
        headers
      end
    end
  end
end
