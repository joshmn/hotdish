require "../params"

module Hotdish
  module Web
    module Forms
      record SubnetForm, host_id : Int64?, cidr : String, gateway : String, dns : String, excluded : String, vlan : String = "" do
        def self.defaults : Forms::SubnetForm
          new(nil, "", "", Hotdish::Settings.get("vm.dns", "").split(',').map(&.strip).reject(&.empty?).join(", "), "")
        end

        def self.from_fields(fields : Params::Fields) : Forms::SubnetForm
          new(
            Params.text(fields, "host_id").try(&.to_i64?),
            Params.text(fields, "cidr") || "",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns").join(", "),
            Params.words(fields, "excluded").join("\n"),
            Params.text(fields, "vlan") || ""
          )
        end
      end
    end
  end
end
