require "./errors"
require "./ipv4"

module Hotdish
  module VMs
    module IPv6
      HEXTET     = /\A[0-9a-f]{1,4}\z/i
      LINK_LOCAL = Cidr.new(0xfe80_u128 << 112, 10)

      def self.parse?(text : String) : UInt128?
        value = text.strip.partition('%')[0]
        return nil if value.empty? || value.count(':') < 2
        halves = value.split("::", remove_empty: false)
        return nil if halves.size > 2
        left = groups(halves[0]) || return nil
        right = halves.size == 2 ? (groups(halves[1]) || return nil) : [] of UInt16
        total = left.size + right.size
        if halves.size == 2
          return nil if total > 7
        else
          return nil unless total == 8
        end
        all = left + Array(UInt16).new(8 - total, 0_u16) + right
        result = 0_u128
        all.each { |group| result = (result << 16) | group.to_u128 }
        result
      end

      private def self.groups(text : String) : Array(UInt16)?
        return [] of UInt16 if text.empty?
        text.split(':').map do |part|
          return nil unless part.matches?(HEXTET)
          part.to_u16(16)
        end
      end

      def self.parse(text : String) : UInt128
        parse?(text) || raise ValidationError.new("#{text.strip.inspect} isn't a valid IPv6 address")
      end

      def self.valid?(text : String) : Bool
        !parse?(text).nil?
      end

      def self.format(value : UInt128) : String
        parts = (0..7).map { |index| ((value >> (112 - index * 16)) & 0xffff_u128).to_u16 }
        best_start = -1
        best_size = 0
        index = 0
        while index < 8
          if parts[index] == 0
            start = index
            while index < 8 && parts[index] == 0
              index += 1
            end
            size = index - start
            if size > best_size && size > 1
              best_start = start
              best_size = size
            end
          else
            index += 1
          end
        end
        hex = parts.map(&.to_s(16))
        return hex.join(':') if best_start < 0
        left = hex[0...best_start].join(':')
        right = hex[(best_start + best_size)..].join(':')
        "#{left}::#{right}"
      end

      def self.normalize(text : String) : String
        format(parse(text))
      end

      def self.mask(prefix : Int32) : UInt128
        prefix == 0 ? 0_u128 : (UInt128::MAX << (128 - prefix))
      end

      def self.link_local?(text : String) : Bool
        value = parse?(text)
        !value.nil? && LINK_LOCAL.contains?(value)
      end

      def self.family(text : String) : Int32?
        stripped = text.strip.partition('/')[0]
        return 4 if IPv4.parse?(stripped)
        return 6 if parse?(stripped)
        nil
      end

      def self.normalize_any(text : String) : String?
        stripped = text.strip
        IPv4.parse?(stripped).try { |value| return IPv4.format(value) }
        parse?(stripped).try { |value| format(value) }
      end

      record Cidr, network : UInt128, prefix : Int32 do
        def self.parse(text : String) : Cidr
          address, slash, bits = text.strip.partition('/')
          prefix = bits.to_i?
          value = IPv6.parse?(address)
          if slash.empty? || prefix.nil? || prefix < 0 || prefix > 128 || value.nil?
            raise ValidationError.new("#{text.strip.inspect} isn't an IPv6 block like 2001:db8:1:2::/64")
          end
          new(value & IPv6.mask(prefix), prefix)
        end

        def mask : UInt128
          IPv6.mask(prefix)
        end

        def size : UInt128
          prefix == 0 ? UInt128::MAX : (1_u128 << (128 - prefix))
        end

        def last : UInt128
          network | ~mask
        end

        def contains?(value : UInt128) : Bool
          (value & mask) == network
        end

        def contains?(text : String) : Bool
          value = IPv6.parse?(text)
          !value.nil? && contains?(value)
        end

        def at(offset : UInt128) : UInt128
          network + offset
        end

        def to_s(io : IO) : Nil
          io << IPv6.format(network) << '/' << prefix
        end
      end
    end
  end
end
