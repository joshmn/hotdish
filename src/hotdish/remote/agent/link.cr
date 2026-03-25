require "../remote"

module Hotdish
  module Remote
    module Agent
      record Link, panel_url : String, host_id : Int64, host_name : String, fallback_urls : Array(String) = [] of String, moved : Bool = false do
        include JSON::Serializable

        MAX_FALLBACKS = 3

        def dial_urls(configured : String? = nil) : Array(String)
          urls = moved ? [panel_url] + fallback_urls + [configured] : [configured, panel_url] + fallback_urls
          urls.compact.map(&.strip).reject(&.empty?).uniq
        end

        def repoint(url : String, dialed : String? = nil) : Link
          previous = [dialed, panel_url].compact + fallback_urls
          kept = previous.map(&.strip).reject { |entry| entry.empty? || entry == url }.uniq.first(MAX_FALLBACKS)
          Link.new(url, host_id, host_name, kept, true)
        end
      end

      module Files
        def self.dir : String
          Paths.agent_keys
        end

        def self.key : String
          File.join(dir, "agent.key")
        end

        def self.certificate : String
          File.join(dir, "agent.pem")
        end

        def self.controller : String
          File.join(dir, "controller.pem")
        end

        def self.ca : String
          File.join(dir, "ca.pem")
        end

        def self.link : String
          File.join(dir, "link.json")
        end

        def self.secret : String
          File.join(dir, "secret.key")
        end

        def self.enrolled? : Bool
          File.exists?(key) && File.exists?(certificate) && File.exists?(controller) && File.exists?(link)
        end

        def self.load_link : Link?
          return nil unless File.exists?(link)
          Link.from_json(File.read(link))
        rescue JSON::ParseException | JSON::SerializableError
          nil
        end

        def self.save_link(value : Link) : Nil
          Dir.mkdir_p(dir)
          staged = "#{link}.new"
          File.write(staged, value.to_json, perm: 0o600)
          File.rename(staged, link)
        end
      end
    end
  end
end
