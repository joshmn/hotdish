require "./errors"
require "./ip_pool"
require "./ipv4"
require "./ipv6"

module Hotdish
  module VMs
    module VmDns
      MAX = 6

      def self.for(vm_id : Int64) : Array(String)?
        text = Hotdish.db.reader.query_one?("SELECT dns FROM vms WHERE id = ?", vm_id, as: String?)
        parse_stored(text)
      end

      def self.parse_stored(text : String?) : Array(String)?
        list = text.try(&.split(',').map(&.strip).reject(&.empty?))
        list && !list.empty? ? list : nil
      end

      def self.apply(addresses : Array(IpPool::Address), dns : Array(String)?) : Array(IpPool::Address)
        return addresses unless dns
        v4 = dns.select { |server| IPv4.parse?(server) }
        v6 = dns.reject { |server| IPv4.parse?(server) }
        addresses.map { |entry| entry.copy_with(dns: entry.ipv6? ? v6 : v4) }
      end

      def self.parse(entries : Array(String)) : Array(String)
        list = entries.flat_map { |entry| entry.split(/[\s,]+/) }.map(&.strip).reject(&.empty?).map do |entry|
          if value = IPv4.parse?(entry)
            IPv4.format(value)
          elsif value = IPv6.parse?(entry)
            IPv6.format(value)
          else
            raise ValidationError.new("#{entry} doesn't look like a DNS server address")
          end
        end.uniq
        raise ValidationError.new("a VM can have up to #{MAX} DNS servers") if list.size > MAX
        list
      end

      def self.effective(addresses : Array(IpPool::Address), dns : Array(String)?) : Array(String)
        apply(addresses, dns).flat_map(&.dns).uniq
      end
    end
  end
end
