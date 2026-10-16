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
        OsProfiles.id_for_image(Settings.string("vm.image"))
      end

      def self.all : Array(Choice)
        images = Images.all.reject(&.iso?)
        default = default_id
        username = configured_username
        choices = OsProfiles.all.compact_map do |profile|
          rows = images.select { |image| !image.custom? && OsProfiles.id_for_image(image.name) == profile.id }
          next if rows.empty?
          Choice.new(profile.id, profile.label, profile.family, profile.family_label, username || profile.default_user,
            rows.map(&.arch).uniq.sort, false, rows.any?(&.enabled?), profile.id == default, profile.family)
        end
        images.select(&.custom?).each do |image|
          choices << Choice.new(image.name, Images.label_for(image), CUSTOM_GROUP, CUSTOM_GROUP_LABEL, username || image.default_username,
            [image.arch], true, image.enabled?, image.name == default, image.behaves_like)
        end
        choices
      end

      def self.offered(arch : String? = nil) : Array(Choice)
        all.select { |choice| choice.enabled? && (arch.nil? || choice.arches.includes?(arch)) }
      end

      def self.find?(id : String) : Choice?
        wanted = id.strip
        all.find { |choice| choice.id == wanted }
      end

      def self.find!(id : String) : Choice
        find?(id) || raise NotFoundError.new("there's no operating system called #{id.strip}. See the list at GET /api/v1/os")
      end

      def self.groups(choices : Array(Choice)) : Array({String, String, Array(Choice)})
        choices.group_by { |choice| {choice.group, choice.group_label} }.map { |(group, label), members| {group, label, members} }
      end

      def self.like_label(like : String) : String
        LIKE_LABELS[like]? || like
      end

      def self.configured_username : String?
        Settings.stored?("vm.username") ? Settings.string("vm.username").strip.presence : nil
      end

      def self.set_enabled(id : String, on : Bool, actor : Audit::Actor) : Choice
        choice = find!(id)
        action = on ? "os.enable" : "os.disable"
        unless on
          if choice.default?
            refuse(action, actor, choice, "#{choice.label} is the default for new VMs. Pick another default first, then turn this one off")
          end
          if offered.none? { |other| other.id != choice.id }
            refuse(action, actor, choice, "#{choice.label} is the only system turned on. Turn another one on first")
          end
        end
        names = Images.all.select { |image| !image.iso? && OsProfiles.id_for_image(image.name) == choice.id }.map(&.name)
        Hotdish.db.transaction do |conn|
          names.each { |name| conn.exec("UPDATE images SET enabled = ? WHERE name = ?", on ? 1 : 0, name) }
        end
        Audit.record(action, actor, choice.id, {"label" => choice.label})
        find!(choice.id)
      end

      def self.set_default(id : String, actor : Audit::Actor) : Choice
        choice = find!(id)
        refuse("os.default", actor, choice, "#{choice.label} is turned off. Turn it on first, then make it the default") unless choice.enabled?
        previous = default_id
        Settings.set("vm.image", choice.id)
        Audit.record("os.default", actor, choice.id, {"label" => choice.label, "previous" => previous})
        find!(choice.id)
      end

      private def self.refuse(action : String, actor : Audit::Actor, choice : Choice, message : String) : NoReturn
        Audit.record(action, actor, choice.id, {"error" => message}, Audit::Result::Failed)
        raise ValidationError.new(message)
      end
    end
  end
end
