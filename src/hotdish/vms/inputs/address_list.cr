module Hotdish
  module VMs
    module Inputs
      class AddressList
        def parse_input(input : String) : IpPool::ParsedInput
          text = input.gsub(/\s*-\s*/, "-")
          tokens = text.split(/[\s,;]+/).reject(&.empty?)
          raise ValidationError.new("enter at least one address") if tokens.empty?
          blocks = [] of IPv4::Cidr
          loose = Set(UInt32).new
          tokens.each do |token|
            if token.includes?('/')
              blocks << parse_block(token)
            elsif token.includes?('-')
              parse_range(token).each { |value| loose << value }
            else
              value = IPv4.parse?(token) || raise junk(token)
              loose << value
            end
          end
          blocks.each_with_index do |block, index|
            blocks[(index + 1)..].each do |other|
              if block.contains?(other.network) || other.contains?(block.network)
                raise ValidationError.new("#{block} and #{other} overlap")
              end
            end
            if inside = loose.find { |value| block.contains?(value) }
              raise ValidationError.new("#{IPv4.format(inside)} is already part of #{block}, which you also entered")
            end
          end
          addresses = loose.to_a.sort!
          raise ValidationError.new("a pool can hold at most #{IpPool::MAX_LIST_SIZE} addresses") if addresses.size > IpPool::MAX_LIST_SIZE
          IpPool::ParsedInput.new(blocks, addresses)
        end

        def derive_prefix(addresses : Array(UInt32), gateway : UInt32) : {Int32, Bool}
          members = addresses + [gateway]
          low = members.min
          high = members.max
          prefix = 32
          while prefix > 0 && (low & IPv4.mask(prefix)) != (high & IPv4.mask(prefix))
            prefix -= 1
          end
          if prefix >= 24
            {prefix, false}
          else
            {32, true}
          end
        end

        private def parse_block(token : String) : IPv4::Cidr
          block = begin
            IPv4::Cidr.parse(token)
          rescue ValidationError
            raise ValidationError.new("#{token.inspect} isn't a block like 1.2.3.0/28")
          end
          if block.prefix < IpPool::MAX_HOSTS_PREFIX
            raise ValidationError.new("#{block} is too big. A block can be at most a /#{IpPool::MAX_HOSTS_PREFIX}")
          end
          block
        end

        private def parse_range(token : String) : Array(UInt32)
          left, _, right = token.partition('-')
          first = IPv4.parse?(left) || raise junk(token)
          last = if right.matches?(/\A\d{1,3}\z/)
                   octet = right.to_i
                   raise junk(token) if octet > 255
                   (first & 0xffffff00_u32) | octet.to_u32
                 else
                   IPv4.parse?(right) || raise junk(token)
                 end
          raise ValidationError.new("#{token} goes backwards. Put the lower address first") if last < first
          if last - first + 1 > IpPool::MAX_LIST_SIZE
            raise ValidationError.new("#{token} is more than #{IpPool::MAX_LIST_SIZE} addresses. Split it up")
          end
          (first..last).to_a
        end

        private def junk(token : String) : ValidationError
          ValidationError.new("#{token.inspect} isn't an IP address, a range like 1.2.3.10-20, or a block like 1.2.3.0/28")
        end

        def list_label(addresses : Array(UInt32)) : String
          return IPv4.format(addresses.first) if addresses.size == 1
          "#{IPv4.format(addresses.first)} to #{IPv4.format(addresses.last)} (#{addresses.size} addresses)"
        end

        def normalize_macs(provider_macs : Hash(String, String)) : Hash(UInt32, String)
          result = {} of UInt32 => String
          provider_macs.each do |address, mac|
            value = IPv4.parse?(address) || raise ValidationError.new("#{address.strip.inspect} isn't an IP address, so it can't have a MAC address")
            text = mac.strip
            next if text.empty?
            raise ValidationError.new("#{text} doesn't look like a MAC address. Use the form 00:16:3e:aa:bb:cc") unless text.matches?(IpPool::MAC_PATTERN)
            result[value] = text.downcase
          end
          result
        end
      end
    end
  end
end
