require "../params"

module Hotdish
  module Web
    module Forms
      record Ipv6Form, host_id : Int64?, cidr : String, mode : String, gateway : String, dns : String, excluded : String, vlan : String = "" do
        def self.defaults : Forms::Ipv6Form
          new(nil, "", "routed", "", Hotdish::Settings.get("vm.dns6", "").split(',').map(&.strip).reject(&.empty?).join(", "), "")
        end

        def self.from_fields(fields : Params::Fields) : Forms::Ipv6Form
          new(
            Params.text(fields, "host_id").try(&.to_i64?),
            Params.text(fields, "cidr") || "",
            Params.text(fields, "mode") == "on_link" ? "on_link" : "routed",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns").join(", "),
            Params.words(fields, "excluded").join(", "),
            Params.text(fields, "vlan") || ""
          )
        end
      end
    end
  end
end
