require "http/client"
require "json"
require "file_utils"
require "../paths"
require "../version"
require "./errors"
require "./args"
require "./prompt"

module Hotdish
  module CLI
    module Upgrade
      REPOSITORY = "joshmn/hotdish"
      API        = "https://api.github.com"

      record Asset, id : Int64, name : String
      record Assets, tag : String, binary : Asset, signature : Asset, deploy : Asset, deploy_signature : Asset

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
        tag = release["tag_name"]?.try(&.as_s?) || raise Failure.new("that release has no tag name")
        list = release["assets"]?.try(&.as_a?) || [] of JSON::Any
        assets = list.compact_map do |entry|
          id = entry["id"]?.try(&.as_i64?)
          name = entry["name"]?.try(&.as_s?)
          Asset.new(id, name) if id && name
        end
        find = ->(name : String) { assets.find { |asset| asset.name == name } || raise Failure.new("release #{tag} has no #{name}, it may still be uploading") }
        Assets.new(tag, find.call(binary_name(arch)), find.call("#{binary_name(arch)}.minisig"), find.call("hotdish-deploy.tar.gz"), find.call("hotdish-deploy.tar.gz.minisig"))
      end

      def self.same_version?(tag : String) : Bool
        tag.lchop('v') == VERSION
      end

      def self.parts(version : String) : Array(Int32)
        version.lchop('v').split('+').first.split('-', 2).first.split('.').map { |part| part.to_i? || 0 }
      end

      def self.prerelease(version : String) : Array(String)
        version.lchop('v').split('+').first.split('-', 2)[1]?.try(&.split('.')) || [] of String
      end

      def self.older?(tag : String, than : String = VERSION) : Bool
        left = parts(tag)
        right = parts(than)
        [left.size, right.size].max.times do |index|
          a = left[index]? || 0
          b = right[index]? || 0
          return a < b if a != b
        end
        prerelease_older?(prerelease(tag), prerelease(than))
      end

      def self.prerelease_older?(left : Array(String), right : Array(String)) : Bool
        return false if left.empty?
        return true if right.empty?
        [left.size, right.size].min.times do |index|
          a = left[index]
          b = right[index]
          next if a == b
          a_number = a.to_i?
          b_number = b.to_i?
          return a_number < b_number if a_number && b_number
          return true if a_number
          return false if b_number
          return a < b
        end
        left.size < right.size
      end

      def self.helper_command(arguments : Array(String)) : {String, Array(String)}
        if LibC.getuid == 0
          {Paths.helper, arguments}
        else
          {"sudo", ["-n", Paths.helper] + arguments}
        end
      end

      def self.run(options : Args::Upgrade) : Int32
        release = fetch_release(options.version)
        assets = pick_assets(release)
        if same_version?(assets.tag) && !options.force
          puts "already on #{assets.tag}, nothing to upgrade"
          return 0
        end
        if older?(assets.tag) && !options.allow_downgrade
          raise Failure.new("#{assets.tag} is older than the #{VERSION} you're running, add --allow-downgrade if you mean to go back")
        end
        if options.check
          puts "#{assets.tag} is available, you're running #{VERSION}"
          return 0
        end
        staging = File.join(Dir.tempdir, "hotdish-upgrade-#{Random::Secure.hex(6)}")
        Dir.mkdir_p(staging, 0o700)
        begin
          files = download_all(assets, staging)
          arguments = ["install-release"]
          arguments << "--allow-downgrade" if options.allow_downgrade
          arguments.concat(files)
          arguments << assets.tag
          command, full = helper_command(arguments)
          status = Process.run(command, full, input: Process::Redirect::Close, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
          raise Failure.new("the install didn't finish. nothing changed unless the lines above say otherwise") unless status.success?
        ensure
          FileUtils.rm_rf(staging)
        end
        puts "upgraded to #{assets.tag}"
        0
      end

      def self.download_all(assets : Assets, staging : String) : Array(String)
        [assets.binary, assets.signature, assets.deploy, assets.deploy_signature].map do |asset|
          path = File.join(staging, asset.name)
          puts "downloading #{asset.name}"
          File.open(path, "w", perm: 0o600) { |file| download(asset, file) }
          path
        end
      end

      def self.fetch_release(tag : String?) : JSON::Any
        path = tag ? "/repos/#{REPOSITORY}/releases/tags/#{tag}" : "/repos/#{REPOSITORY}/releases/latest"
        headers = github_headers
        headers["Accept"] = "application/vnd.github+json"
        response = HTTP::Client.get("#{API}#{path}", headers)
        unless response.success?
          raise Failure.new("github answered #{response.status_code} when asked for the release")
        end
        JSON.parse(response.body)
      end

      def self.download(asset : Asset, io : IO) : Nil
        headers = github_headers
        headers["Accept"] = "application/octet-stream"
        url = "#{API}/repos/#{REPOSITORY}/releases/assets/#{asset.id}"
        5.times do
          redirect = nil
          HTTP::Client.get(URI.parse(url), headers) do |response|
            if response.status.redirection?
              redirect = response.headers["Location"]?
            elsif response.success?
              IO.copy(response.body_io, io)
              io.flush
              return
            else
              raise Failure.new("github answered #{response.status_code} when downloading #{asset.name}")
            end
          end
          url = redirect || raise Failure.new("github sent a redirect with no location")
        end
        raise Failure.new("too many redirects while downloading #{asset.name}")
      end

      private def self.github_headers : HTTP::Headers
        headers = HTTP::Headers.new
        headers["User-Agent"] = "hotdish-upgrade"
        headers["X-GitHub-Api-Version"] = "2022-11-28"
        headers
      end
    end
  end
end
