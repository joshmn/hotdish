module Hotdish
  module Web
    module Params
      class LimitsInput
        def limits(fields : Fields, current : Hotdish::HostTypes::VmLimits) : Hotdish::HostTypes::VmLimits
          return Hotdish::HostTypes::VmLimits.new if Params.bool(Params.text(fields, "none"), false)
          values = Hotdish::VMs::Limits.to_hash(current)
          Hotdish::VMs::Limits::FIELDS.each do |field|
            next unless fields.has_key?(field.key)
            value = Params.int(Params.text(fields, field.key), field.label) || 0_i64
            raise Hotdish::VMs::ValidationError.new("#{field.label} can be at most #{field.max} #{field.unit}") if value > field.max
            raise Hotdish::VMs::ValidationError.new("#{field.label} can't be negative") if value < 0
            values[field.key] = value.to_i32
          end
          Hotdish::VMs::Limits.validate!(Hotdish::VMs::Limits.from_hash(values))
        end
      end
    end
  end
end
