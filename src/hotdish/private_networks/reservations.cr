module Hotdish
  module PrivateNetworks
    class Reservations
      @@reserved_addresses = {} of Int64 => Set(String)
      @@reserved_macs = Set(String).new
      @@mutex = Mutex.new

      def reserve(network : Network) : {String, String}
        @@mutex.synchronize do
          held = @@reserved_addresses[network.id]? || Set(String).new
          used = Repo.used_addresses(network.id) | held
          address = (Service::FIRST_HOST..Service::LAST_HOST).map { |host| "#{network.base}.#{host}" }.find { |candidate| !used.includes?(candidate) }
          raise RefusedError.new("#{network.name} has no free addresses left") unless address
          mac = loop do
            candidate = MacAddress.random
            break candidate unless @@reserved_macs.includes?(candidate) || Repo.mac_taken?(candidate)
          end
          held << address
          @@reserved_addresses[network.id] = held
          @@reserved_macs << mac
          {address, mac}
        end
      end

      def release(network : Network, address : String, mac : String) : Nil
        @@mutex.synchronize do
          @@reserved_addresses[network.id]?.try(&.delete(address))
          @@reserved_macs.delete(mac)
        end
      end
    end
  end
end
