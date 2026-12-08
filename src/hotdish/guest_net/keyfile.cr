require "digest/sha256"
require "socket"
require "./routing"

module Hotdish
  module GuestNet
    class Error < Exception
    end

    MAC_PATTERN = /\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i

    module Keyfile
      DIRECTORY = "/etc/NetworkManager/system-connections"
      MAIN_ID   = "hotdish-main"

      record Address, address : String, prefix : Int32, gateway : String = "", on_link : Bool = false

      record V6, addresses : Array(Address), gateway : String, dns : Array(String)

      def self.main_path : String
        File.join(DIRECTORY, "#{MAIN_ID}.nmconnection")
      end

      def self.private_id(network_id : Int64) : String
        "hotdish-private-#{network_id}"
      end

      def self.private_path(network_id : Int64) : String
        File.join(DIRECTORY, "#{private_id(network_id)}.nmconnection")
      end

      def self.uuid(seed : String) : String
        hex = Digest::SHA256.hexdigest(seed)
        variant = ((hex[16].to_i(16) & 0x3) | 0x8).to_s(16)
        "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-#{variant}#{hex[17, 3]}-#{hex[20, 12]}"
      end

      def self.main_uuid(mac : String) : String
        uuid("hotdish-main-#{mac.downcase}")
      end

      def self.main(mac : String, addresses : Array(Address), gateway : String, dns : Array(String), on_link : Bool = false, ipv6 : V6? = nil) : String
        check_mac!(mac)
        raise Error.new("a VM needs at least one address") if addresses.empty? && (ipv6.nil? || ipv6.addresses.empty?)
        String.build do |io|
          io << "[connection]\n"
          io << "id=" << MAIN_ID << "\n"
          io << "uuid=" << main_uuid(mac) << "\n"
          io << "type=ethernet\n"
          io << "autoconnect=true\n"
          io << "autoconnect-priority=100\n"
          io << "\n[ethernet]\n"
          io << "mac-address=" << mac.upcase << "\n"
          io << "\n[ipv4]\n"
          v6_addresses = ipv6.try(&.addresses) || [] of Address
          plan = Routing.plan(route_entries(addresses, gateway, on_link) + route_entries(v6_addresses, ipv6.try(&.gateway) || "", true))
          if addresses.empty?
            io << "method=disabled\n"
          else
            io << "method=manual\n"
            addresses.each_with_index do |entry, index|
              check_address!(entry.address)
              raise Error.new("prefix #{entry.prefix} is out of range, use 1 to 32") unless (1..32).includes?(entry.prefix)
              io << "address" << index + 1 << "=" << entry.address << "/" << entry.prefix << "\n"
            end
            check_address!(gateway)
            if on_link
              io << "route1=0.0.0.0/0," << gateway << "\n"
              io << "route1_options=onlink=true\n"
            else
              io << "gateway=" << gateway << "\n"
            end
            plan.tables_for(false).each { |table| check_address!(table.gateway) }
            Routing.write_keyfile(io, plan, false, on_link ? 2 : 1)
            unless dns.empty?
              dns.each { |server| check_address!(server) }
              io << "dns=" << dns.join(';') << ";\n"
              io << "ignore-auto-dns=true\n"
            end
            io << "may-fail=false\n"
          end
          io << "\n[ipv6]\n"
          if v6 = ipv6
            write_ipv6(io, v6, plan)
          else
            io << "method=ignore\n"
          end
        end
      end

      private def self.route_entries(addresses : Array(Address), gateway : String, on_link : Bool) : Array(Routing::Entry)
        addresses.map do |entry|
          own = entry.gateway.empty? ? gateway : entry.gateway
          Routing::Entry.new(entry.address, entry.prefix, own, entry.gateway.empty? ? on_link : entry.on_link)
        end
      end

      private def self.write_ipv6(io : IO, v6 : V6, plan : Routing::Plan) : Nil
        io << "method=manual\n"
        io << "addr-gen-mode=eui64\n"
        v6.addresses.each_with_index do |entry, index|
          check_address6!(entry.address)
          raise Error.new("prefix #{entry.prefix} is out of range, use 1 to 128") unless (1..128).includes?(entry.prefix)
          io << "address" << index + 1 << "=" << entry.address << "/" << entry.prefix << "\n"
        end
        check_address6!(v6.gateway)
        io << "route1=::/0," << v6.gateway << "\n"
        io << "route1_options=onlink=true\n"
        plan.tables_for(true).each { |table| check_address6!(table.gateway) }
        Routing.write_keyfile(io, plan, true, 2)
        unless v6.dns.empty?
          v6.dns.each { |server| check_address6!(server) }
          io << "dns=" << v6.dns.join(';') << ";\n"
          io << "ignore-auto-dns=true\n"
        end
        io << "may-fail=false\n"
      end

      def self.private(network_id : Int64, mac : String, address : String, prefix : Int32, trusted_zone : Bool) : String
        check_mac!(mac)
        check_address!(address)
        id = private_id(network_id)
        String.build do |io|
          io << "[connection]\n"
          io << "id=" << id << "\n"
          io << "uuid=" << uuid("#{id}-#{mac.downcase}") << "\n"
          io << "type=ethernet\n"
          io << "autoconnect=true\n"
          io << "zone=trusted\n" if trusted_zone
          io << "\n[ethernet]\n"
          io << "mac-address=" << mac.upcase << "\n"
          io << "\n[ipv4]\n"
          io << "method=manual\n"
          io << "address1=" << address << "/" << prefix << "\n"
          io << "never-default=true\n"
          io << "\n[ipv6]\n"
          io << "method=ignore\n"
        end
      end

      private def self.check_mac!(mac : String) : Nil
        raise Error.new("#{mac.inspect} isn't a MAC address") unless MAC_PATTERN.matches?(mac)
      end

      private def self.check_address6!(address : String) : Nil
        valid = Socket::IPAddress.valid_v6?(address) rescue false
        raise Error.new("#{address.inspect} isn't an IPv6 address") unless valid
      end

      private def self.check_address!(address : String) : Nil
        raise Error.new("#{address.inspect} isn't an IPv4 address") unless address.matches?(/\A(?:\d{1,3}\.){3}\d{1,3}\z/) && address.split('.').all? { |part| part.to_i <= 255 }
      end
    end

    module Scripts
      NM_ACTIVATE = <<-'BASH'
        set -eu
        mac=$(printf '%s' "$1" | tr 'a-f' 'A-F')
        ours="$2"
        nmcli connection reload
        dev=""
        for path in /sys/class/net/*; do
          if [ -r "$path/address" ] && [ "$(tr 'a-f' 'A-F' < "$path/address")" = "$mac" ]; then dev=$(basename "$path"); fi
        done
        nmcli -g UUID,TYPE connection show | while IFS=: read -r uuid kind; do
          [ "$uuid" = "$ours" ] && continue
          [ "$kind" = "802-3-ethernet" ] || continue
          bound_mac=$(nmcli -g 802-3-ethernet.mac-address connection show "$uuid" | tr -d '\\' | tr 'a-f' 'A-F')
          bound_dev=$(nmcli -g connection.interface-name connection show "$uuid")
          if [ "$bound_mac" = "$mac" ] || { [ -n "$dev" ] && [ "$bound_dev" = "$dev" ]; } || { [ -z "$bound_mac" ] && [ -z "$bound_dev" ]; }; then
            nmcli connection modify "$uuid" connection.autoconnect no
          fi
        done
        if ! nmcli connection up uuid "$ours"; then
          sleep 2
          [ "$(nmcli -g GENERAL.STATE connection show uuid "$ours" 2>/dev/null)" = activated ] || exit 1
          echo "NetworkManager reported an error but the connection is up"
        fi
        BASH

      NM_PRIVATE_UP = <<-'BASH'
        set -eu
        nmcli connection reload
        nmcli connection up id "$1"
        BASH

      NM_PRIVATE_DOWN = <<-'BASH'
        rm -f "$2"
        nmcli connection down id "$1" >/dev/null 2>&1 || true
        nmcli connection reload
        BASH

      UFW_ALLOW = <<-'SH'
        command -v ufw >/dev/null 2>&1 || exit 0
        ufw allow in on "$1" >/dev/null && echo allowed
        SH

      UFW_DENY = <<-'SH'
        command -v ufw >/dev/null 2>&1 || exit 0
        ufw delete allow in on "$1" >/dev/null 2>&1 || true
        SH

      FIREWALLD_TRUST = <<-'SH'
        command -v firewall-cmd >/dev/null 2>&1 || exit 0
        firewall-cmd --state >/dev/null 2>&1 || exit 0
        mac=$(printf '%s' "$1" | tr 'A-F' 'a-f')
        for path in /sys/class/net/*; do
          if [ -r "$path/address" ] && [ "$(cat "$path/address")" = "$mac" ]; then
            firewall-cmd --zone=trusted --change-interface="$(basename "$path")" >/dev/null && echo allowed
          fi
        done
        SH
    end
  end
end
