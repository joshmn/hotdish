require "./queries/system_choices"
require "./commands/set_system_enabled"
require "./commands/set_default_system"
require "./system_guard"
require "json"
require "../os_profiles"
require "../settings"
require "../audit"
require "./errors"
require "./images"

module Hotdish
  module VMs
    module Systems
      CUSTOM_GROUP       = "custom"
      CUSTOM_GROUP_LABEL = "Your images"

      LIKES = {
        "ubuntu" => "ubuntu-24.04",
        "debian" => "debian-13",
        "rhel"   => "almalinux-9",
      }

      LIKE_LABELS = {
        "ubuntu" => "Ubuntu-like",
        "debian" => "Debian-like",
        "rhel"   => "RHEL-like",
      }

      LIKE_USERS = {
        "ubuntu" => "ubuntu",
        "debian" => "debian",
        "rhel"   => "cloud-user",
      }

      record Choice,
        id : String,
        label : String,
        group : String,
        group_label : String,
        username : String,
        arches : Array(String),
        custom : Bool,
        enabled : Bool,
        default : Bool,
        behaves_like : String do
        include JSON::Serializable

        def enabled? : Bool
          enabled
        end

        def custom? : Bool
          custom
        end

        def default? : Bool
          default
        end
      end

      def self.default_id : String
        Queries::SystemChoices.new.default_id
      end

      def self.all : Array(Choice)
        Queries::SystemChoices.new.all
      end

      def self.offered(arch : String? = nil) : Array(Choice)
        Queries::SystemChoices.new.offered(arch)
      end

      def self.find?(id : String) : Choice?
        Queries::SystemChoices.new.find?(id)
      end

      def self.find!(id : String) : Choice
        Queries::SystemChoices.new.find!(id)
      end

      def self.groups(choices : Array(Choice)) : Array({String, String, Array(Choice)})
        Queries::SystemChoices.new.groups(choices)
      end

      def self.like_label(like : String) : String
        Queries::SystemChoices.new.like_label(like)
      end

      def self.configured_username : String?
        Queries::SystemChoices.new.configured_username
      end

      def self.set_enabled(id : String, on : Bool, actor : Audit::Actor) : Choice
        Commands::SetSystemEnabled.new(id, on, actor).call
      end

      def self.set_default(id : String, actor : Audit::Actor) : Choice
        Commands::SetDefaultSystem.new(id, actor).call
      end
    end
  end
end
