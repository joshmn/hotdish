require "./hosts/repo"
require "./host"

module Hotdish
  module Hosts
    @@hosts = {} of Int64 => Host
    @@mutex = Mutex.new

    def self.register(host : Host) : Host
      @@mutex.synchronize { @@hosts[host.id] = host }
      host
    end

    def self.unregister(id : Int64) : Nil
      @@mutex.synchronize { @@hosts.delete(id) }
    end

    def self.get(id : Int64) : Host
      @@mutex.synchronize { @@hosts[id]? } || raise Host::NotFound.new("host #{id} isn't connected")
    end

    def self.get?(id : Int64) : Host?
      @@mutex.synchronize { @@hosts[id]? }
    end

    def self.all : Array(Host)
      @@mutex.synchronize { @@hosts.values }
    end

    def self.clear : Nil
      @@mutex.synchronize { @@hosts.clear }
    end
  end
end
