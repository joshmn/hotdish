module Hotdish
  module VMs
    record VM, id : Int64, host_id : Int64, name : String

    module Repo
      class_property all : Array(VM) = [] of VM
    end

    module IpPool
      class_property free : Hash(Int64, Int32) = {} of Int64 => Int32
      class_property? failing : Bool = false

      def self.free_count(host_id : Int64) : Int32
        raise "pool unavailable" if failing?
        free.fetch(host_id, 100)
      end
    end
  end

  module Tailscale
    record Device, id : String, hostname : String, addresses : Array(String), online : Bool, last_seen : String?

    class Client
      property devices : Array(Device) = [] of Device
    end

    class_property client : Client? = nil

    def self.client? : Client?
      client
    end
  end
end
