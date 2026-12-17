module Hotdish
  module Web
    module Params
      class AddressInput
        def address(fields : Fields) : String?
          mode = Params.text(fields, "address_mode")
          return if mode == "auto"
          value = Params.text(fields, "address", "ip")
          value = nil if value.try(&.downcase) == "auto"
          raise Hotdish::VMs::ValidationError.new("pick an address, or choose the next free one") if mode == "pick" && value.nil?
          value
        end

        def family(fields : Fields) : Int32?
          case Params.text(fields, "family").try(&.downcase)
          when nil         then nil
          when "6", "ipv6" then 6
          when "4", "ipv4" then 4
          else                  raise Hotdish::VMs::ValidationError.new("family must be 4 or 6")
          end
        end

        def ip_version(fields : Fields) : String
          value = Params.text(fields, "ip_version", "addresses").try(&.downcase) || "both"
          case value
          when "both", "ipv4", "ipv6" then value
          when "4"                    then "ipv4"
          when "6"                    then "ipv6"
          else                             raise Hotdish::VMs::ValidationError.new("ip_version must be both, ipv4 or ipv6")
          end
        end
      end
    end
  end
end
