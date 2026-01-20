require "http/client"
require "json"
require "../remote"
require "../tls"

module Hotdish
  module Remote
    module Agent
      module Upgrade
        REPOSITORY     = "joshmn/hotdish"
        API            = "https://api.github.com"
        MAX_BINARY     = 256_i64 * 1024 * 1024
        MAX_SIGNATURE  = 8192_i64
        MAX_REDIRECTS  =        5
        DEADLINE       = 8.minutes
        VERSION_FORMAT = /\A\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?\z/

        record Asset, id : Int64, name : String

        abstract class Source
          abstract def find(tag : String, names : Array(String)) : Hash(String, Asset)
          abstract def download(asset : Asset, io : IO, limit : Int64, deadline : Time::Instant) : Nil
        end

        class GitHubSource < Source
          def initialize(@token : String)
          end

          def self.from_etc : GitHubSource
            path = File.join(Paths.etc, "github-token")
            raise Error.new("this host has no github token at #{path}") unless File.exists?(path)
            token = File.read(path).strip
            raise Error.new("the github token at #{path} is empty") if token.empty?
            new(token)
          end

          def find(tag : String, names : Array(String)) : Hash(String, Asset)
            headers = base_headers
            headers["Accept"] = "application/vnd.github+json"
            response = begin
              HTTP::Client.get("#{API}/repos/#{REPOSITORY}/releases/tags/#{tag}", headers)
            rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
              raise Error.new("couldn't reach github: #{error.message}")
            end
            raise Error.new("github answered #{response.status_code} for release #{tag}") unless response.success?
            release = JSON.parse(response.body)
            list = release["assets"]?.try(&.as_a?) || [] of JSON::Any
            found = {} of String => Asset
            list.each do |entry|
              id = entry["id"]?.try(&.as_i64?)
              name = entry["name"]?.try(&.as_s?)
              found[name] = Asset.new(id, name) if id && name && names.includes?(name)
            end
            names.each { |name| found[name]? || raise Error.new("release #{tag} has no #{name} asset") }
            found
          end

          def download(asset : Asset, io : IO, limit : Int64, deadline : Time::Instant) : Nil
            headers = base_headers
            headers["Accept"] = "application/octet-stream"
            url = "#{API}/repos/#{REPOSITORY}/releases/assets/#{asset.id}"
            (MAX_REDIRECTS + 1).times do
              uri = URI.parse(url)
              raise Error.new("won't download #{asset.name} over anything but https") unless uri.scheme == "https"
              client = HTTP::Client.new(uri)
              client.connect_timeout = 10.seconds
              client.read_timeout = 60.seconds
              redirect = nil
              begin
                client.get(uri.request_target, headers) do |response|
                  if response.status.redirection?
                    redirect = response.headers["Location"]?
                  elsif response.success?
                    copy_capped(response.body_io, io, limit, deadline, asset.name)
                    return
                  else
                    raise Error.new("github answered #{response.status_code} downloading #{asset.name}")
                  end
                end
              ensure
                client.close
              end
              url = URI.parse(url).resolve(redirect || raise Error.new("github redirected without a location")).to_s
              headers.delete("Authorization")
            end
            raise Error.new("too many redirects downloading #{asset.name}")
          end

          private def copy_capped(source : IO, io : IO, limit : Int64, deadline : Time::Instant, name : String) : Nil
            total = 0_i64
            buffer = Bytes.new(65536)
            while (count = source.read(buffer)) > 0
              total += count
              raise Error.new("#{name} is bigger than the #{limit} byte cap") if total > limit
              raise Error.new("downloading #{name} took too long") if Time.instant > deadline
              io.write(buffer[0, count])
            end
          end

          private def base_headers : HTTP::Headers
            headers = HTTP::Headers.new
            headers["Authorization"] = "Bearer #{@token}"
            headers["User-Agent"] = "hotdish-agent"
            headers["X-GitHub-Api-Version"] = "2022-11-28"
            headers
          end
        end

        class PanelSource < Source
          def initialize(@panel_url : String, @context : OpenSSL::SSL::Context::Client)
          end

          def find(tag : String, names : Array(String)) : Hash(String, Asset)
            @tag = tag
            names.to_h { |name| {name, Asset.new(0_i64, name)} }
          end

          def download(asset : Asset, io : IO, limit : Int64, deadline : Time::Instant) : Nil
            tag = @tag || raise Error.new("no release tag was picked before the download")
            host, port = TLS.parse_url(@panel_url)
            client = HTTP::Client.new(host, port, tls: @context)
            client.connect_timeout = 15.seconds
            client.read_timeout = 5.minutes
            begin
              client.get("/agent/release/#{tag}/#{asset.name}") do |response|
                unless response.success?
                  raise Error.new("the panel couldn't hand over #{asset.name}: #{response.body_io.gets_to_end[0, 300]}")
                end
                total = 0_i64
                buffer = Bytes.new(65536)
                while (count = response.body_io.read(buffer)) > 0
                  total += count
                  raise Error.new("#{asset.name} is bigger than the #{limit} byte cap") if total > limit
                  raise Error.new("downloading #{asset.name} took too long") if Time.instant > deadline
                  io.write(buffer[0, count])
                end
              end
            rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
              raise Error.new("couldn't reach the panel for #{asset.name}: #{error.message}")
            ensure
              client.close
            end
          end

          @tag : String? = nil
        end

        DEPLOY_NAME = "hotdish-deploy.tar.gz"

        record Staged, binary : String, signature : String, deploy : String, deploy_signature : String, version : String

        def self.valid_version?(version : String) : Bool
          VERSION_FORMAT.matches?(version)
        end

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

        def self.staging_dir : String
          File.join(Paths.host, "staging")
        end

        def self.stage(version : String, source : Source = GitHubSource.from_etc, arch : String = self.arch, dir : String = staging_dir) : Staged
          raise Error.new("#{version} isn't a version number") unless valid_version?(version)
          raise Error.new("unknown architecture #{arch}") unless arch.in?("amd64", "arm64")
          tag = "v#{version}"
          name = binary_name(arch)
          signature_name = "#{name}.minisig"
          deploy_signature_name = "#{DEPLOY_NAME}.minisig"
          assets = source.find(tag, [name, signature_name, DEPLOY_NAME, deploy_signature_name])
          Dir.mkdir_p(dir, 0o700)
          File.chmod(dir, 0o700)
          clear(dir)
          binary = File.join(dir, "#{name}-#{version}")
          signature = "#{binary}.minisig"
          deploy = File.join(dir, "#{DEPLOY_NAME}-#{version}")
          deploy_signature = "#{deploy}.minisig"
          deadline = Time.instant + DEADLINE
          begin
            File.open(binary, "w", perm: 0o600) { |file| source.download(assets[name], file, MAX_BINARY, deadline) }
            File.open(signature, "w", perm: 0o600) { |file| source.download(assets[signature_name], file, MAX_SIGNATURE, deadline) }
            File.open(deploy, "w", perm: 0o600) { |file| source.download(assets[DEPLOY_NAME], file, MAX_BINARY, deadline) }
            File.open(deploy_signature, "w", perm: 0o600) { |file| source.download(assets[deploy_signature_name], file, MAX_SIGNATURE, deadline) }
            raise Error.new("the downloaded hotdish binary is empty") if File.size(binary) == 0
            raise Error.new("the downloaded deploy bundle is empty") if File.size(deploy) == 0
            raise Error.new("the downloaded deploy signature is empty") if File.size(deploy_signature) == 0
            raise Error.new("the downloaded binary signature is empty") if File.size(signature) == 0
          rescue error
            discard(binary, signature, deploy, deploy_signature)
            raise error
          end
          Staged.new(binary, signature, deploy, deploy_signature, version)
        end

        def self.clear(dir : String) : Nil
          Dir.each_child(dir) { |entry| File.delete?(File.join(dir, entry)) }
        rescue File::Error
        end

        def self.discard(*paths : String) : Nil
          paths.each { |path| File.delete?(path) }
        end

        def self.install(staged : Staged, sudo : Array(String) = ["sudo", "-n"]) : Nil
          command = sudo + [Paths.helper, "install-release", staged.binary, staged.signature, staged.deploy, staged.deploy_signature, "v#{staged.version.lchop("v")}"]
          result = Shell.run(command.first, command[1..], timeout: 2.minutes)
          unless result.success?
            discard(staged.binary, staged.signature, staged.deploy, staged.deploy_signature)
            raise Error.new("the install step refused the release: #{result.stderr.strip.presence || result.stdout.strip.presence || "exit #{result.exit_code}"}")
          end
        end
      end
    end
  end
end
