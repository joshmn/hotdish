require "http/client"
require "digest/sha256"
require "../remote"

module Hotdish
  module Remote
    module Agent
      module Upgrade
        MAX_REDIRECTS = 5

        def self.fetch(url : String, redirects : Int32 = 0, &block : IO -> T) : T forall T
          raise Error.new("refusing to download from #{url}") unless url.starts_with?("https://")
          raise Error.new("too many redirects") if redirects > MAX_REDIRECTS
          location = nil
          result = nil
          HTTP::Client.get(url) do |response|
            if response.status_code.in?(301, 302, 303, 307, 308)
              location = response.headers["Location"]?
            elsif response.status_code == 200
              result = block.call(response.body_io)
            else
              raise Error.new("#{url} answered #{response.status_code}")
            end
          end
          if location
            return fetch(URI.parse(url).resolve(location).to_s, redirects + 1, &block)
          end
          result.as(T)
        end

        def self.install(version : String, url : String, executable : String = Process.executable_path || raise(Error.new("can't find the running binary"))) : Nil
          expected = fetch("#{url}.sha256") { |io| io.gets_to_end.strip.split(/\s+/).first }
          raise Error.new("the release checksum is malformed") unless expected.matches?(/\A[0-9a-f]{64}\z/i)
          staged = "#{executable}.new"
          digest = Digest::SHA256.new
          File.open(staged, "w", perm: 0o755) do |file|
            fetch(url) do |io|
              buffer = Bytes.new(65536)
              while (count = io.read(buffer)) > 0
                digest.update(buffer[0, count])
                file.write(buffer[0, count])
              end
            end
          end
          unless digest.final.hexstring.downcase == expected.downcase
            File.delete(staged)
            raise Error.new("downloaded binary does not match its checksum, refusing to install")
          end
          File.rename(staged, executable)
          Log.info { "installed #{version}, restarting" }
        end
      end
    end
  end
end
