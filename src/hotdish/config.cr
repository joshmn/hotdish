require "yaml"

module Hotdish
  enum Role
    All
    Controller
    Agent

    def self.from_name?(string : String) : Role?
      value = string.strip.downcase
      return Controller if value == "panel"
      parse?(value)
    end

    def runs_controller? : Bool
      all? || self == Controller
    end

    def runs_host? : Bool
      all? || agent?
    end
  end

  module RoleConverter
    def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : Role
      unless node.is_a?(YAML::Nodes::Scalar)
        node.raise "expected a role name, one of all, panel or agent"
      end
      Role.from_name?(node.value) || node.raise "unknown role #{node.value}, use all, panel or agent"
    end

    def self.to_yaml(value : Role, yaml : YAML::Nodes::Builder) : Nil
      value.to_yaml(yaml)
    end
  end

  class Config
    include YAML::Serializable

    property listen : String = "127.0.0.1"
    property port : Int32 = 8040
    @[YAML::Field(converter: Hotdish::RoleConverter)]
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
