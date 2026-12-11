require "../params"

module Hotdish
  module Web
    module Forms
      record HostIpForm, addresses : String, gateway : String, dns : String, provider_macs : Bool, macs : String, vlan : String = "" do
        def self.provider_macs(fields : Params::Fields) : Hash(String, String)
          macs = {} of String => String
          Forms::HostIpForm.lines(fields["macs"]?).each do |line|
            parts = line.split(/[\s,=]+/).reject(&.empty?)
            unless parts.size == 2
              raise Hotdish::VMs::ValidationError.new("#{line.inspect} needs an IP address and a MAC address, like 203.0.113.10 52:54:00:12:34:56")
            end
            macs[parts[0]] = parts[1]
          end
          macs
        end

        def self.defaults : Forms::HostIpForm
          new("", "", Hotdish::Settings.get("vm.dns", "").split(',').map(&.strip).reject(&.empty?).join(", "), false, "")
        end

        def self.from_fields(fields : Params::Fields) : Forms::HostIpForm
          new(
            Params.text(fields, "addresses") || "",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns").join(", "),
            Params.bool(Params.text(fields, "provider_macs"), false),
            lines(fields["macs"]?).join("\n"),
            Params.text(fields, "vlan") || ""
          )
        end

        def self.lines(value : String | Array(String) | Nil) : Array(String)
          items = case value
                  when Array(String) then value
                  when String        then value.lines
                  else                    [] of String
                  end
          items.map(&.strip).reject(&.empty?)
        end
      end
    end
  end
end
