require "xml"
require "socket"
require "../host"

module Hotdish
  class LocalHost < Host
    module Nwfilter
      PREFIX          = "hotdish-fw-"
      BASE            = "clean-traffic"
      DUAL_BASE       = "hotdish-clean-traffic"
      V6_ONLY_BASE    = "hotdish-clean-traffic-v6"
      V6_GUARD        = "hotdish-no-ipv6-spoofing"
      BASES           = {BASE, DUAL_BASE, V6_ONLY_BASE}
      NDP_TYPES       = {1, 2, 3, 4, 135, 136}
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

      def self.base_for(addresses : Array(String)) : String
        v6 = addresses.any?(&.includes?(':'))
        v4 = addresses.any? { |address| !address.includes?(':') }
        return BASE unless v6
        v4 ? DUAL_BASE : V6_ONLY_BASE
      end

      def self.base?(filter : String?) : Bool
        BASES.includes?(filter)
      end

      def self.parameter_name(address : String) : String
        address.includes?(':') ? "IPV6" : "IP"
      end

      def self.guard_xml(uuid : String? = nil) : String
        XML.build_fragment(indent: "  ") do |builder|
          builder.element("filter", name: V6_GUARD, chain: "ipv6-hotdish", priority: "-610") do
            builder.element("uuid") { builder.text(uuid) } if uuid
            {"134", "137"}.each do |type|
              builder.element("rule", action: "drop", direction: "out", priority: "100") do
                builder.element("ipv6", protocol: "icmpv6", type: type)
              end
            end
            builder.element("rule", action: "drop", direction: "in", priority: "100") do
              builder.element("ipv6", protocol: "icmpv6", type: "137")
            end
            builder.element("rule", action: "return", direction: "out", priority: "200") do
              builder.element("ipv6", srcipaddr: "::", srcipmask: "128", protocol: "icmpv6")
            end
            builder.element("rule", action: "return", direction: "out", priority: "200") do
              builder.element("ipv6", srcipaddr: "fe80::", srcipmask: "10", protocol: "icmpv6")
            end
            builder.element("rule", action: "return", direction: "out", priority: "500") do
              builder.element("ipv6", srcipaddr: "$IPV6")
            end
            builder.element("rule", action: "drop", direction: "out", priority: "1000")
          end
        end
      end

      def self.base_xml(name : String, uuid : String? = nil) : String
        raise Host::Error.new("#{name} isn't a base filter Hot Dish uses") unless name == DUAL_BASE || name == V6_ONLY_BASE
        XML.build_fragment(indent: "  ") do |builder|
          builder.element("filter", name: name, chain: "root") do
            builder.element("uuid") { builder.text(uuid) } if uuid
            builder.element("filterref", filter: "no-mac-spoofing")
            if name == DUAL_BASE
              builder.element("filterref", filter: "no-ip-spoofing")
              builder.element("rule", action: "accept", direction: "out", priority: "-650") do
                builder.element("mac", protocolid: "ipv4")
              end
              builder.element("filterref", filter: "allow-incoming-ipv4")
              builder.element("filterref", filter: "no-arp-spoofing")
              builder.element("rule", action: "accept", direction: "inout", priority: "-500") do
                builder.element("mac", protocolid: "arp")
              end
            end
            builder.element("filterref", filter: V6_GUARD)
            builder.element("rule", action: "accept", direction: "out", priority: "-590") do
              builder.element("mac", protocolid: "ipv6")
            end
            builder.element("filterref", filter: "allow-incoming-ipv6")
            builder.element("filterref", filter: "no-other-l2-traffic")
            builder.element("filterref", filter: "qemu-announce-self")
          end
        end
      end

      def self.rebase(xml : String, base : String) : String
        document = XML.parse(xml)
        name = document.xpath_node("/filter").try(&.["name"]?) || raise Host::Error.new("the firewall filter from libvirt has no name")
        render(name, rules_of(xml), uuid(xml), base)
      end

      def self.rules_of(xml : String) : Array(HostTypes::FirewallRule)
        document = XML.parse(xml)
        document.xpath_nodes("/filter/rule[@action='accept'][@direction='in'][@priority='#{ALLOWED}']").compact_map do |rule|
          child = rule.children.find(&.element?) || next
          protocol = case child.name
                     when "all", "all-ipv6" then "any"
                     when "icmp", "icmpv6"  then "icmp"
                     when "tcp", "tcp-ipv6" then "tcp"
                     when "udp", "udp-ipv6" then "udp"
                     else                        next
                     end
          source = child["srcipaddr"]?.try { |address| "#{address}/#{child["srcipmask"]? || (address.includes?(':') ? "128" : "32")}" } || "any"
          HostTypes::FirewallRule.new(protocol, child["dstportstart"]?.try(&.to_i?), child["dstportend"]?.try(&.to_i?), source)
        end.uniq
      end

      def self.forward_rules(rules : Array(HostTypes::FirewallRule)) : Array(String)
        rules.compact_map do |rule|
          network = source(rule.source)
          next if network && !network[0].includes?(':')
          from = rule.port_from
          to = rule.port_to
          [rule.protocol, from.try(&.to_s) || "", to && to != from ? to.to_s : "", network ? "#{network[0]}/#{network[1]}" : "any"].join(',')
        end.uniq
      end

      def self.base_of(xml : String) : String?
        XML.parse(xml).xpath_node("/filter/filterref").try(&.["filter"]?)
      rescue XML::Error
        nil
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

      def self.render(name : String, rules : Array(HostTypes::FirewallRule), uuid : String? = nil, base : String = BASE) : String
        validate!(rules)
        raise Host::Error.new("#{base} isn't a base filter Hot Dish uses") unless base?(base)
        XML.build_fragment(indent: "  ") do |builder|
          builder.element("filter", name: name, chain: "root") do
            builder.element("uuid") { builder.text(uuid) } if uuid
            builder.element("filterref", filter: base)
            builder.element("rule", action: "accept", direction: "out", priority: OUTBOUND.to_s) do
              builder.element("all", state: "NEW,ESTABLISHED,RELATED")
            end
            builder.element("rule", action: "accept", direction: "in", priority: ESTABLISHED.to_s) do
              builder.element("all", state: "ESTABLISHED,RELATED")
            end
            builder.element("rule", action: "accept", direction: "in", priority: TAILSCALE.to_s) do
              builder.element("udp", dstportstart: TAILSCALE_PORT.to_s)
            end
            builder.element("rule", action: "accept", direction: "out", priority: OUTBOUND.to_s) do
              builder.element("all-ipv6", state: "NEW,ESTABLISHED,RELATED")
            end
            builder.element("rule", action: "accept", direction: "in", priority: ESTABLISHED.to_s) do
              builder.element("all-ipv6", state: "ESTABLISHED,RELATED")
            end
            {"out", "in"}.each do |direction|
              NDP_TYPES.each do |type|
                builder.element("rule", action: "accept", direction: direction, priority: ESTABLISHED.to_s, statematch: "false") do
                  builder.element("icmpv6", type: type.to_s)
                end
              end
            end
            builder.element("rule", action: "accept", direction: "in", priority: TAILSCALE.to_s) do
              builder.element("udp-ipv6", dstportstart: TAILSCALE_PORT.to_s)
            end
            rules.uniq.each do |rule|
              network = source(rule.source)
              v6_source = network.try(&.[0].includes?(':')) || false
              if network.nil? || !v6_source
                builder.element("rule", action: "accept", direction: "in", priority: ALLOWED.to_s) do
                  builder.element(element(rule.protocol), attributes(rule, network))
                end
              end
              if network.nil? || v6_source
                builder.element("rule", action: "accept", direction: "in", priority: ALLOWED.to_s) do
                  builder.element(element6(rule.protocol), attributes(rule, network))
                end
              end
            end
            builder.element("rule", action: "drop", direction: "in", priority: DENY_EVERYTHING.to_s) do
              builder.element("all")
            end
            builder.element("rule", action: "drop", direction: "in", priority: DENY_EVERYTHING.to_s) do
              builder.element("all-ipv6")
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

      private def self.element6(protocol : String) : String
        case protocol
        when "any"  then "all-ipv6"
        when "icmp" then "icmpv6"
        else             "#{protocol}-ipv6"
        end
      end

      private def self.attributes(rule : HostTypes::FirewallRule, network : {String, Int32}?) : Hash(String, String)
        attributes = {} of String => String
        if network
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
        if address.includes?(':')
          prefix = slash.empty? ? 128 : bits.to_i?
          unless prefix && prefix >= 0 && prefix <= 128 && address.matches?(/\A[0-9a-fA-F:]+\z/) && Socket::IPAddress.valid_v6?(address)
            raise Host::Error.new("#{text} isn't a valid firewall source (use an address, a cidr range or any)")
          end
          return if prefix == 0
          return {address, prefix}
        end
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
