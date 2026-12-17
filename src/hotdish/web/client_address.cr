module Hotdish
  module Web
    class ClientAddress
      def client_ip(env : HTTP::Server::Context) : String?
        peer = env.request.remote_address.as?(::Socket::IPAddress).try(&.address)
        return peer unless trusted_proxy?(env)
        forwarded = env.request.headers["X-Forwarded-For"]?.try(&.split(",").last?.try(&.strip))
        forwarded.presence || peer
      end

      def trusted_proxy?(env : HTTP::Server::Context) : Bool
        peer = env.request.remote_address.as?(::Socket::IPAddress).try(&.address)
        return false if peer.nil?
        return true if loopback?(peer)
        (Settings.get("panel.trusted_proxies") || "").split(/[\s,]+/).reject(&.empty?).any? { |range| in_range?(peer, range) }
      end

      def in_range?(address : String, range : String) : Bool
        base, _, bits = range.partition('/')
        ip = ipv4_value(address.lchop("::ffff:"))
        net = ipv4_value(base)
        return address == range if ip.nil? || net.nil?
        size = bits.empty? ? 32 : (bits.to_i? || return false)
        return false unless 0 <= size <= 32
        mask = size == 0 ? 0_u32 : (0xffffffff_u32 << (32 - size))
        (ip & mask) == (net & mask)
      end

      def ipv4_value(address : String) : UInt32?
        parts = address.split('.')
        return nil unless parts.size == 4
        parts.reduce(0_u32) do |acc, part|
          octet = part.to_u8? || return nil
          (acc << 8) | octet
        end
      end

      def loopback?(address : String) : Bool
        address.starts_with?("127.") || address == "::1" || address == "::ffff:127.0.0.1"
      end
    end
  end
end
