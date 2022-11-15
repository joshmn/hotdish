require "json"
require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module QemuImg
        def self.virtual_size(text : String) : Int64
          JSON.parse(text)["virtual-size"].as_i64
        rescue error : JSON::ParseException | KeyError | TypeCastError
          raise Error.new("qemu-img info output isn't valid: #{error.message}")
        end
      end
    end
  end
end
