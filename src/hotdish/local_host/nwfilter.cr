require "xml"
require "socket"
require "../host"

module Hotdish
  class LocalHost < Host
    module Nwfilter
      PREFIX          = "hotdish-fw-"
      BASE            = "clean-traffic"
      TAILSCALE_PORT  = 41641
      PROTOCOLS       = {"tcp", "udp", "icmp", "any"}
      PORT_PROTOCOLS  = {"tcp", "udp"}
      MAX_RULES       = 500
      NAME_PATTERN    = /\A[a-z][a-z0-9-]{0,62}\z/
      OUTBOUND        = 100
      ESTABLISHED     = 110
      TAILSCALE       = 120
      ALLOWED         = 200
      DENY_EVERYTHING = 900

      def self.name_for(vm : String) : String
        raise Host::Error.new("#{vm} isn't a valid VM name") unless NAME_PATTERN.matches?(vm)
        "#{PREFIX}#{vm}"
      end

      def self.ours?(filter : String?, vm : String) : Bool
        filter == "#{PREFIX}#{vm}"
      end

      def self.validate!(rules : Array(HostTypes::FirewallRule)) : Nil
        raise Host::Error.new("a firewall can have at most #{MAX_RULES} rules") if rules.size > MAX_RULES
        rules.each do |rule|
          raise Host::Error.new("#{rule.protocol} isn't a firewall protocol (use tcp, udp, icmp or any)") unless PROTOCOLS.includes?(rule.protocol)
          validate_ports!(rule)
          source(rule.source)
        end
      end

      private def self.validate_ports!(rule : HostTypes::FirewallRule) : Nil
        from = rule.port_from
        to = rule.port_to
        unless PORT_PROTOCOLS.includes?(rule.protocol)
          raise Host::Error.new("#{rule.protocol} firewall rules can't have ports") if from || to
          return
        end
        raise Host::Error.new("a firewall port range needs a first port") if to && !from
        return unless from
        raise Host::Error.new("firewall port #{from} isn't between 1 and 65535") unless port?(from)
        raise Host::Error.new("firewall port #{to} isn't between 1 and 65535") if to && !port?(to)
        raise Host::Error.new("firewall port range #{from}-#{to} ends before it starts") if to && to < from
      end

      def self.render(name : String, rules : Array(HostTypes::FirewallRule), uuid : String? = nil) : String
        validate!(rules)
        XML.build_fragment(indent: "  ") do |builder|
          builder.element("filter", name: name, chain: "root") do
            builder.element("uuid") { builder.text(uuid) } if uuid
            builder.element("filterref", filter: BASE)
            builder.element("rule", action: "accept", direction: "out", priority: OUTBOUND.to_s) do
              builder.element("all", state: "NEW,ESTABLISHED,RELATED")
            end
            builder.element("rule", action: "accept", direction: "in", priority: ESTABLISHED.to_s) do
              builder.element("all", state: "ESTABLISHED,RELATED")
            end
            builder.element("rule", action: "accept", direction: "in", priority: TAILSCALE.to_s) do
              builder.element("udp", dstportstart: TAILSCALE_PORT.to_s)
            end
            rules.uniq.each do |rule|
              builder.element("rule", action: "accept", direction: "in", priority: ALLOWED.to_s) do
                builder.element(element(rule.protocol), attributes(rule))
              end
            end
            builder.element("rule", action: "drop", direction: "in", priority: DENY_EVERYTHING.to_s) do
              builder.element("all")
            end
          end
        end
      end

      def self.uuid(xml : String) : String?
        XML.parse(xml).xpath_node("/filter/uuid").try(&.content.strip.presence)
      rescue XML::Error
        nil
      end

      private def self.element(protocol : String) : String
        protocol == "any" ? "all" : protocol
      end

      private def self.attributes(rule : HostTypes::FirewallRule) : Hash(String, String)
        attributes = {} of String => String
        if network = source(rule.source)
          attributes["srcipaddr"] = network[0]
          attributes["srcipmask"] = network[1].to_s
        end
        if from = rule.port_from
          attributes["dstportstart"] = from.to_s
          to = rule.port_to
          attributes["dstportend"] = to.to_s if to && to != from
        end
        attributes
      end

      private def self.port?(port : Int32) : Bool
        port >= 1 && port <= 65535
      end

      private def self.source(text : String) : {String, Int32}?
        return if text == "any"
        address, slash, bits = text.partition('/')
        prefix = slash.empty? ? 32 : bits.to_i?
        unless prefix && prefix >= 0 && prefix <= 32 && address.count('.') == 3 && Socket::IPAddress.valid_v4?(address)
          raise Host::Error.new("#{text} isn't a valid firewall source (use an address, a cidr range or any)")
        end
        return if prefix == 0
        {address, prefix}
      end
    end
  end
end
