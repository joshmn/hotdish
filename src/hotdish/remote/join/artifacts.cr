require "digest/sha256"
require "../../shell"
require "../../version"
require "../releases"
require "../installer/files"
require "../installer/probe"
require "./tarball"

module Hotdish
  module Remote
    module Join
      module Artifacts
        ARCHES = ["amd64", "arm64"]

        class Unavailable < Remote::Error
        end

        class_property binary_override : String? = nil
        class_property release_fetcher : Proc(String, String, String) = ->(tag : String, name : String) { Releases.fetch(tag, name) }

        @@hashes = {} of String => {Int64, Time, String}
        @@deploy : {Bytes, String}? = nil
        @@lock = Mutex.new

        def self.panel_arch : String
          Installer::Probe.panel_arch
        end

        def self.own_binary : String
          binary_override || Process.executable_path || raise Unavailable.new("the panel can't find its own program to hand out")
        end

        def self.binary_path(arch : String) : String
          raise Unavailable.new("Hot Dish runs on amd64 and arm64, not #{arch}") unless ARCHES.includes?(arch)
          return own_binary if arch == panel_arch
          release_binary(arch)
        end

        def self.binary_sha(arch : String) : String
          sha256(binary_path(arch))
        end

        def self.sha256(path : String) : String
          info = File.info(path)
          @@lock.synchronize do
            if cached = @@hashes[path]?
              return cached[2] if cached[0] == info.size && cached[1] == info.modification_time
            end
            digest = Digest::SHA256.new
            File.open(path) do |file|
              buffer = Bytes.new(65536)
              while (count = file.read(buffer)) > 0
                digest.update(buffer[0, count])
              end
            end
            hex = digest.final.hexstring
            @@hashes[path] = {info.size, info.modification_time, hex}
            hex
          end
        end

        def self.deploy_tar : Bytes
          deploy[0]
        end

        def self.deploy_sha : String
          deploy[1]
        end

        def self.deploy : {Bytes, String}
          @@lock.synchronize do
            @@deploy ||= begin
              entries = Installer::Files::MODES.map { |name, mode| Tarball::Entry.new(name, mode, Installer::Files.read(name)) }
              bytes = Tarball.build(entries)
              {bytes, Digest::SHA256.hexdigest(bytes)}
            end
          end
        end

        def self.minisign_key : String
          Installer::Files.read("install.sh").match(/^MINISIGN_PUBLIC_KEY="([A-Za-z0-9+\/=]+)"/m).try(&.[1]) || raise Unavailable.new("the install files have no signing key")
        end

        def self.release_binary(arch : String) : String
          tag = "v#{Hotdish::VERSION}"
          name = "hotdish-linux-#{arch}"
          begin
            path = release_fetcher.call(tag, name)
            signature = release_fetcher.call(tag, "#{name}.minisig")
          rescue error
            raise Unavailable.new("the panel couldn't download the #{arch} build of Hot Dish #{Hotdish::VERSION}: #{error.message}")
          end
          verify(path, signature, "hotdish #{Hotdish::VERSION} #{arch}")
          path
        end

        def self.verify(path : String, signature : String, expected : String) : Nil
          result = begin
            Shell.run("minisign", ["-V", "-m", path, "-x", signature, "-P", minisign_key], timeout: 60.seconds)
          rescue error
            raise Unavailable.new("the panel can't check the signature on the downloaded build, minisign isn't working: #{error.message}")
          end
          raise Unavailable.new("the panel can't check the signature on the downloaded build, minisign isn't installed on it or can't be run: #{result.stderr.strip}") if result.exit_code == 127
          raise Unavailable.new("the signature on the downloaded build doesn't check out") unless result.success?
          comment = (result.stdout + "\n" + result.stderr).match(/^Trusted comment: (.*)$/m).try(&.[1].strip)
          raise Unavailable.new("the signature on the downloaded build is for something else (#{comment})") unless comment == expected
        end

        def self.reset : Nil
          @@lock.synchronize do
            @@hashes.clear
            @@deploy = nil
          end
        end
      end
    end
  end
end
