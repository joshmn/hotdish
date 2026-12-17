module Hotdish
  module Isos
    module Commands
      class SetDefaultFolder
        def initialize(@raw : String, @actor : Audit::Actor)
        end

        def call : Nil
          folder = @raw.strip.presence
          checked = folder.try { |value| Folder.check_folder!(value) }
          Folder.refuse_busy_default!(checked || IsoRules::DEFAULT_FOLDER)
          Settings.set(FOLDER_SETTING, checked || "")
          Audit.record("settings.iso_folder", @actor, nil, {"folder" => checked || IsoRules::DEFAULT_FOLDER})
        end
      end
    end
  end
end
