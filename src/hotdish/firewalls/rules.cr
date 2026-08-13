require "json"
require "../host/types"
require "../vms/ipv4"
require "../vms/ipv6"
require "./errors"

module Hotdish
  module Firewalls
    TAILNET   = "100.64.0.0/10"
    PROTOCOLS = {"tcp", "udp", "icmp", "any"}
    MAX_RULES = 100
    MAX_NOTE  = 200
    MAX_NAME  =  60

    record RuleInput, protocol : String, ports : String, source : String, note : String = ""

    record Rule,
      protocol : String,
      port_from : Int32?,
      port_to : Int32?,
      source : String,
      note : String do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Rule
        new(rs.read(String), rs.read(Int32?), rs.read(Int32?), rs.read(String), rs.read(String))
      end

      def ports? : Bool
        protocol == "tcp" || protocol == "udp"
      end

      def ports_text : String
        from = port_from
        return "" unless from
        to = port_to
        to && to != from ? "#{from}-#{to}" : from.to_s
      end

      def ports_label : String
        return "" unless ports?
        ports_text.presence || "All ports"
      end

      def protocol_label : String
        protocol == "any" ? "Any" : protocol.upcase
      end

      def source_label : String
        case source
        when "any"     then "Anywhere"
        when "tailnet" then "My tailnet"
        else                source
        end
      end

      def source_kind : String
        source == "any" || source == "tailnet" ? source : "custom"
      end

      def cidr : String
        source_kind == "custom" ? source : ""
      end

      def summary : String
        phrase = case source
                 when "any"     then "anywhere"
                 when "tailnet" then "your tailnet"
                 else                source
                 end
        [protocol_label, ports_label.presence, "from", phrase].compact.join(" ")
      end

      def to_host : HostTypes::FirewallRule
        HostTypes::FirewallRule.new(protocol, port_from, port_to, source == "tailnet" ? TAILNET : source)
      end
    end

    module Rules
      def self.parse(input : RuleInput) : Rule
        protocol = input.protocol.strip.downcase
        raise ValidationError.new("each rule needs a protocol: TCP, UDP, ICMP or any") unless PROTOCOLS.includes?(protocol)
        from, to = ports(protocol, input.ports.strip)
        note = input.note.strip
        raise ValidationError.new("rule notes are limited to #{MAX_NOTE} characters") if note.size > MAX_NOTE
        Rule.new(protocol, from, to, source(input.source), note)
      end

      def self.parse_all(inputs : Array(RuleInput)) : Array(Rule)
        raise ValidationError.new("a firewall is limited to #{MAX_RULES} rules") if inputs.size > MAX_RULES
        inputs.map_with_index do |input, index|
          parse(input)
        rescue error : ValidationError
          raise ValidationError.new("rule #{index + 1}: #{error.message}")
        end
      end

      def self.source(text : String) : String
        value = text.strip
        case value.downcase
        when "", "any", "anywhere", "0.0.0.0/0", "::/0" then return "any"
        when "tailnet", "my tailnet"                    then return "tailnet"
        when "custom"                                   then raise ValidationError.new("type the addresses this rule allows, like 203.0.113.0/24")
        end
        return source6(text, value) if value.includes?(':')
        value = "#{value}/32" unless value.includes?('/')
        cidr = begin
          VMs::IPv4::Cidr.parse(value)
        rescue VMs::ValidationError
          raise ValidationError.new("#{text.strip} isn't an address or range like 203.0.113.0/24")
        end
        return "any" if cidr.prefix == 0
        "#{VMs::IPv4.format(cidr.network)}/#{cidr.prefix}"
      end

      private def self.source6(text : String, value : String) : String
        value = "#{value}/128" unless value.includes?('/')
        cidr = begin
          VMs::IPv6::Cidr.parse(value)
        rescue VMs::ValidationError
          raise ValidationError.new("#{text.strip} isn't an address or range like 2001:db8::/32")
        end
        return "any" if cidr.prefix == 0
        "#{VMs::IPv6.format(cidr.network)}/#{cidr.prefix}"
      end

      private def self.ports(protocol : String, text : String) : {Int32?, Int32?}
        unless protocol == "tcp" || protocol == "udp"
          portless!(protocol, text)
          return {nil, nil}
        end
        return {nil, nil} if text.empty? || text.downcase == "all"
        range(text)
      end

      private def self.portless!(protocol : String, text : String) : Nil
        return if text.empty?
        raise ValidationError.new("#{protocol == "any" ? "rules for any protocol" : "ICMP rules"} can't have a port, leave it empty")
      end

      private def self.range(text : String) : {Int32?, Int32?}
        first, dash, last = text.partition('-')
        from = port(first)
        to = dash.empty? ? nil : port(last)
        raise ValidationError.new("#{text} isn't a port or range like 80 or 8000-8100") unless from && (dash.empty? || to)
        raise ValidationError.new("the port range #{text} goes backwards") if to && to < from
        {from, to == from ? nil : to}
      end

      private def self.port(text : String) : Int32?
        value = text.strip
        return unless value.matches?(/\A\d{1,5}\z/)
        number = value.to_i
        number >= 1 && number <= 65535 ? number : nil
      end
    end
  end
end
