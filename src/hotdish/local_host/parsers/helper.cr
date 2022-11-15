require "json"
require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Helper
        def self.pending_updates(text : String) : HostTypes::PendingUpdates
          HostTypes::PendingUpdates.from_json(text)
        rescue error : JSON::ParseException | JSON::SerializableError
          raise Error.new("pending-updates output isn't valid: #{error.message}")
        end

        def self.smart(text : String) : Array(HostTypes::SmartReport)
          Array(HostTypes::SmartReport).from_json(text)
        rescue error : JSON::ParseException | JSON::SerializableError
          raise Error.new("smart output isn't valid: #{error.message}")
        end

        def self.hardening(text : String) : Array(HostTypes::HardeningCheck)
          Array(HostTypes::HardeningCheck).from_json(text)
        rescue error : JSON::ParseException | JSON::SerializableError
          raise Error.new("harden-check output isn't valid: #{error.message}")
        end
      end
    end
  end
end
