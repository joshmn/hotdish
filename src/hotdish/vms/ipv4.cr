require "./errors"

module Hotdish
  module VMs
    module IPv4
      OCTET = /\A(0|[1-9][0-9]{0,2})\z/

      def self.parse?(text : String) : UInt32?
        parts = text.strip.split('.')
        return nil unless parts.size == 4
        value = 0_u32
        parts.each do |part|
          return nil unless part.matches?(OCTET)
          octet = part.to_i
          return nil if octet > 255
          value = (value << 8) | octet.to_u32
        end
        value
      end

      def self.parse(text : String) : UInt32
        parse?(text) || raise ValidationError.new("#{text.strip.inspect} isn't a valid IPv4 address")
      end

      def self.valid?(text : String) : Bool
        !parse?(text).nil?
      end

      def self.format(value : UInt32) : String
        "#{(value >> 24) & 0xff}.#{(value >> 16) & 0xff}.#{(value >> 8) & 0xff}.#{value & 0xff}"
      end

      def self.normalize(text : String) : String
        format(parse(text))
      end

      def self.strip_prefix(text : String) : String
        text.partition('/')[0]
      end

      def self.mask(prefix : Int32) : UInt32
        prefix == 0 ? 0_u32 : (UInt32::MAX << (32 - prefix))
      end

      record Cidr, network : UInt32, prefix : Int32 do
        def self.parse(text : String) : Cidr
          address, slash, bits = text.strip.partition('/')
          prefix = bits.to_i?
          if slash.empty? || prefix.nil? || prefix < 0 || prefix > 32
            raise ValidationError.new("#{text.strip.inspect} isn't a subnet like 10.0.0.0/24")
          end
          new(IPv4.parse(address) & IPv4.mask(prefix), prefix)
        end

        def mask : UInt32
          IPv4.mask(prefix)
        end

        def broadcast : UInt32
          network | ~mask
        end

        def size : UInt64
          1_u64 << (32 - prefix)
        end

        def contains?(value : UInt32) : Bool
          (value & mask) == network
        end

        def contains?(text : String) : Bool
          value = IPv4.parse?(text)
          !value.nil? && contains?(value)
        end

        def hosts : Array(UInt32)
          first, last = if prefix >= 31
                          {network, broadcast}
                        else
                          {network + 1, broadcast - 1}
                        end
          result = Array(UInt32).new((last - first + 1).to_i)
          value = first
          while value <= last
            result << value
            break if value == UInt32::MAX
            value += 1
          end
          result
        end

        def to_s(io : IO) : Nil
          io << IPv4.format(network) << '/' << prefix
        end
      end
    end
  end
end
