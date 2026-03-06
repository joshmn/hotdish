require "json"

module Hotdish
  module HostHardening
    class ChoiceError < Exception
    end

    SSH_LISTEN = ["tailscale", "allowlist", "anywhere", "closed"]
    FIREWALL   = ["tailscale", "extra", "off"]
    PROTOCOLS  = {"tcp" => "tcp", "udp" => "udp", "both" => "any"}

    MAX_ENTRIES = 64
    SERVICE     = /\A\d+(?:-\d+)?\/(?:tcp|udp|both)\z/

    record Choices,
      ssh_listen : String = "tailscale",
      ssh_allow : Array(String) = [] of String,
      ssh_keys_only : Bool = true,
      firewall : String = "tailscale",
      firewall_allow : Array(String) = [] of String,
      kernel : Bool = true,
      logs : Bool = true,
      updates : Bool = true,
      time_sync : Bool = true,
      libvirt_guests : Bool = true,
      agent_port : Int32 = 0 do
      include JSON::Serializable

      def self.update_message(name : String) : String
        "update #{name} to change these. its agent is older than the panel and only knows the standard hardening. press Upgrade agent on the Hosts page, then try again"
      end

      def factory? : Bool
        self == Choices.new
      end

      def same_as?(other : Choices) : Bool
        self == other
      end

      def turned_off?(key : String) : Bool
        case key
        when "ssh_key_only"        then !ssh_keys_only
        when "ssh_tailscale_only"  then ssh_listen != "tailscale"
        when "firewall"            then firewall == "off"
        when "sysctl"              then !kernel
        when "journald"            then !logs
        when "unattended_upgrades" then !updates
        when "chrony"              then !time_sync
        when "libvirt_guests"      then !libvirt_guests
        else                            false
        end
      end

      def to_options : String
        lines = [
          "version=1",
          "ssh_listen=#{ssh_listen}",
          "ssh_allow=#{ssh_allow.join(" ")}",
          "ssh_keys_only=#{yes(ssh_keys_only)}",
          "firewall=#{firewall}",
          "firewall_allow=#{firewall == "extra" ? firewall_allow.map { |entry| Choices.helper_entry(entry) }.join(",") : ""}",
          "kernel=#{yes(kernel)}",
          "logs=#{yes(logs)}",
          "updates=#{yes(updates)}",
          "time_sync=#{yes(time_sync)}",
          "libvirt_guests=#{yes(libvirt_guests)}",
          "agent_port=#{agent_port}",
        ]
        lines.join("\n") + "\n"
      end

      private def yes(value : Bool) : String
        value ? "yes" : "no"
      end

      def validate!(tailscale : Bool? = nil) : Nil
        raise ChoiceError.new("pick how SSH should listen") unless SSH_LISTEN.includes?(ssh_listen)
        raise ChoiceError.new("pick what the firewall should do") unless FIREWALL.includes?(firewall)
        raise ChoiceError.new("the agent port has to be between 0 and 65535") unless 0 <= agent_port <= 65535
        if ssh_listen == "allowlist"
          raise ChoiceError.new("add at least one address that may use SSH, like your own IP") if ssh_allow.empty?
          raise ChoiceError.new("limiting SSH to some addresses needs the firewall. Turn the firewall on, or let SSH answer anywhere") if firewall == "off"
        end
        if ssh_listen == "tailscale" && tailscale == false
          raise ChoiceError.new("this host isn't on Tailscale, so SSH can't be limited to your tailnet. Pick another choice for SSH")
        end
        raise ChoiceError.new("there are more than #{MAX_ENTRIES} SSH addresses") if ssh_allow.size > MAX_ENTRIES
        raise ChoiceError.new("there are more than #{MAX_ENTRIES} firewall entries") if firewall_allow.size > MAX_ENTRIES
        ssh_allow.each { |entry| Choices.address(entry) }
        firewall_allow.each { |entry| Choices.firewall_entry(entry) }
      end

      def summary : String
        ssh = case ssh_listen
              when "allowlist" then "SSH only answers the addresses you listed"
              when "anywhere"  then "SSH answers on every address"
              when "closed"    then "SSH is closed and the panel's Terminal still works"
              else                  "SSH only answers on your tailnet"
              end
        if ssh_listen != "closed"
          ssh += ssh_keys_only ? " and stops taking passwords" : " and keeps taking passwords"
        end
        firewall_text = case firewall
                        when "off"   then "the firewall stays off"
                        when "extra" then "a firewall keeps out everything but your tailnet and the extras you listed"
                        else              "a firewall keeps out everything but your tailnet"
                        end
        parts = [ssh, firewall_text]
        parts << "security updates get turned on" if updates
        parts.join(", ")
      end

      def self.address(text : String) : String
        value = text.strip.downcase
        address, slash, prefix = value.partition('/')
        bad = ChoiceError.new("#{text.size > 45 ? "that" : text} isn't an IP address or range. Use something like 203.0.113.4 or 203.0.113.0/24")
        if address.matches?(/\A(?:0|[1-9]\d{0,2})(?:\.(?:0|[1-9]\d{0,2})){3}\z/)
          raise bad unless address.split('.').all? { |part| part.to_i <= 255 }
          limit = 32
        elsif address.matches?(/\A[0-9a-f:]{2,39}\z/) && address.count(':') >= 2 && address.scan("::").size <= 1
          limit = 128
        else
          raise bad
        end
        unless slash.empty?
          raise bad unless prefix.matches?(/\A(?:0|[1-9]\d{0,2})\z/) && prefix.to_i <= limit
        end
        value
      end

      def self.port(text : String) : String
        bad = ChoiceError.new("#{text} isn't a port. Use a number from 1 to 65535, or a range like 8000-8100")
        match = text.match(/\A([1-9]\d{0,4})(?:-([1-9]\d{0,4}))?\z/) || raise bad
        from = match[1].to_i
        to = (match[2]? || match[1]).to_i
        raise bad unless from <= 65535 && to <= 65535 && from <= to
        from == to ? from.to_s : "#{from}-#{to}"
      end

      def self.firewall_entry(text : String) : String
        words = text.strip.downcase.split(/\s+/).reject(&.empty?)
        words = words.reject { |word| word.in?("port", "from") }
        help = "Use a port like 443, a port and protocol like 51820/udp, an address like 203.0.113.4, or both like 203.0.113.4 8080"
        raise ChoiceError.new("#{text.strip} isn't something the firewall understands. #{help}") if words.empty? || words.size > 2
        source = nil
        service = nil
        words.each do |word|
          if word.matches?(/\A[\d-]+(?:\/[a-z]+)?\z/) && !word.includes?('.')
            raise ChoiceError.new("#{text.strip} has two ports. #{help}") if service
            service = word
          else
            raise ChoiceError.new("#{text.strip} has two addresses. #{help}") if source
            source = address(word)
          end
        end
        return source.not_nil! unless service
        number, _, protocol = service.partition('/')
        protocol = "tcp" if protocol.empty?
        protocol = "both" if protocol.in?("any", "all", "tcp+udp", "tcpudp")
        raise ChoiceError.new("#{protocol} isn't a protocol the firewall knows. Use tcp, udp or both") unless PROTOCOLS.has_key?(protocol)
        canonical = "#{port(number)}/#{protocol}"
        source ? "#{source} #{canonical}" : canonical
      end

      def self.helper_entry(entry : String) : String
        words = entry.split(' ')
        if words.size == 2
          source, service = words[0], words[1]
        elsif words[0].matches?(SERVICE)
          source, service = "any", words[0]
        else
          return "#{words[0]} any any"
        end
        number, _, protocol = service.partition('/')
        "#{source} #{number} #{PROTOCOLS[protocol]? || "tcp"}"
      end

      def self.parse_addresses(text : String) : Array(String)
        list = text.split(/[\s,]+/).reject(&.empty?).map { |entry| address(entry) }.uniq
        raise ChoiceError.new("there are more than #{MAX_ENTRIES} SSH addresses") if list.size > MAX_ENTRIES
        list
      end

      def self.parse_firewall(text : String) : Array(String)
        list = text.split(/[\n,]+/).map(&.strip).reject(&.empty?).map { |entry| firewall_entry(entry) }.uniq
        raise ChoiceError.new("there are more than #{MAX_ENTRIES} firewall entries") if list.size > MAX_ENTRIES
        list
      end
    end
  end
end
