module Hotdish
  module VMs
    class PoolValidation
      def parse_dns(dns : Array(String)) : Array(String)
        list = dns.flat_map { |entry| entry.split(/[\s,]+/) }.map(&.strip).reject(&.empty?).map do |entry|
          IPv4.parse?(entry).try { |value| IPv4.format(value) } || raise ValidationError.new("#{entry} isn't a valid DNS server address")
        end
        raise ValidationError.new("add at least one DNS server") if list.empty?
        list
      end

      def check_vlan!(vlan : Int32?) : Nil
        return unless vlan
        raise ValidationError.new("a VLAN ID is a number from 1 to 4094") unless IpPool::VLAN_RANGE.includes?(vlan)
      end

      def vlan_details(details : Hash(String, String), vlan : Int32?) : Hash(String, String)
        vlan ? details.merge({"vlan" => vlan.to_s}) : details
      end

      def ensure_free_of_other_pools(conn : DB::Connection, host_id : Int64, addresses : Array(UInt32)) : Nil
        existing = conn.query_all(
          "SELECT i.address FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ?", host_id, as: String
        ).to_set
        addresses.each do |value|
          text = IPv4.format(value)
          raise ValidationError.new("#{text} is already in another pool") if existing.includes?(text)
        end
      end

      def parse_vlan(value : String?) : Int32?
        text = (value || "").strip.downcase.lchop("vlan").strip
        return nil if text.empty?
        number = text.to_i?
        raise ValidationError.new("a VLAN ID is a number from 1 to 4094") unless number && IpPool::VLAN_RANGE.includes?(number)
        number
      end
    end
  end
end
