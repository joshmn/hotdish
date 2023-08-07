require "../remote"

module Hotdish
  module Remote
    module Agent
      record Link, panel_url : String, host_id : Int64, host_name : String do
        include JSON::Serializable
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
          File.write(link, value.to_json, perm: 0o600)
        end
      end
    end
  end
end
