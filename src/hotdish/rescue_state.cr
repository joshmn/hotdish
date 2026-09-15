require "./paths"

module Hotdish
  module RescueState
    DOMAIN_FILE  = "domain.xml"
    STATE_FILE   = "state"
    OVERLAY_FILE = "rescue.qcow2"
    BASE_FILE    = "base.img"
    SEED_FILE    = "seed.iso"
    NVRAM_FILE   = "VARS.fd"

    def self.dir(name : String) : String
      File.join(Paths.rescues, name)
    end

    def self.domain_file(name : String) : String
      File.join(dir(name), DOMAIN_FILE)
    end

    def self.active?(name : String) : Bool
      File.exists?(domain_file(name))
    end

    def self.refusal(name : String, what : String) : String
      "#{name} is in rescue mode, so #{what} is paused until you leave rescue mode"
    end
  end
end
