require "yaml"

module Hotdish
  enum Role
    All
    Controller
    Agent

    def runs_controller? : Bool
      all? || self == Controller
    end

    def runs_host? : Bool
      all? || agent?
    end
  end

  class Config
    include YAML::Serializable

    property listen : String = "127.0.0.1"
    property port : Int32 = 8040
    property role : Role = Role::All
    property host_driver : String = "local"
    property panel_url : String? = nil

    def initialize
    end

    def self.load(path : String = Paths.config_file) : Config
      return new unless File.exists?(path)
      from_yaml(File.read(path))
    end
  end
end
