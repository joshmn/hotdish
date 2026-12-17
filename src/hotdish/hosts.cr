require "./hosts/registry"
require "./hosts/repo"
require "./host"

module Hotdish
  module Hosts
    def self.register(host : Host) : Host
      Hotdish.application.hosts.register(host)
    end

    def self.unregister(id : Int64) : Nil
      Hotdish.application.hosts.unregister(id)
    end

    def self.get(id : Int64) : Host
      Hotdish.application.hosts.get(id)
    end

    def self.get?(id : Int64) : Host?
      Hotdish.application.hosts.get?(id)
    end

    def self.all : Array(Host)
      Hotdish.application.hosts.all
    end

    def self.clear : Nil
      Hotdish.application.hosts.clear
    end
  end
end
