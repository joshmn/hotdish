module Hotdish
  module VMs
    module Queries
      class SystemChoices
        def default_id : String
          OsProfiles.id_for_image(Settings.string("vm.image"))
        end

        def all : Array(Systems::Choice)
          images = Images.all.reject(&.iso?)
          default = default_id
          username = configured_username
          choices = OsProfiles.all.compact_map do |profile|
            rows = images.select { |image| !image.custom? && OsProfiles.id_for_image(image.name) == profile.id }
            next if rows.empty?
            Systems::Choice.new(profile.id, profile.label, profile.family, profile.family_label, username || profile.default_user,
              rows.map(&.arch).uniq.sort, false, rows.any?(&.enabled?), profile.id == default, profile.family)
          end
          images.select(&.custom?).each do |image|
            choices << Systems::Choice.new(image.name, Images.label_for(image), Systems::CUSTOM_GROUP, Systems::CUSTOM_GROUP_LABEL, username || image.default_username,
              [image.arch], true, image.enabled?, image.name == default, image.behaves_like)
          end
          choices
        end

        def offered(arch : String? = nil) : Array(Systems::Choice)
          all.select { |choice| choice.enabled? && (arch.nil? || choice.arches.includes?(arch)) }
        end

        def find?(id : String) : Systems::Choice?
          wanted = id.strip
          all.find { |choice| choice.id == wanted }
        end

        def find!(id : String) : Systems::Choice
          find?(id) || raise NotFoundError.new("there's no operating system called #{id.strip}. See the list at GET /api/v1/os")
        end

        def groups(choices : Array(Systems::Choice)) : Array({String, String, Array(Systems::Choice)})
          choices.group_by { |choice| {choice.group, choice.group_label} }.map { |(group, label), members| {group, label, members} }
        end

        def like_label(like : String) : String
          Systems::LIKE_LABELS[like]? || like
        end

        def configured_username : String?
          Settings.stored?("vm.username") ? Settings.string("vm.username").strip.presence : nil
        end
      end
    end
  end
end
