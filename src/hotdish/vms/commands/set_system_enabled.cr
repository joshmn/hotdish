module Hotdish
  module VMs
    module Commands
      class SetSystemEnabled
        def initialize(@id : String, @on : Bool, @actor : Audit::Actor)
        end

        def call : Systems::Choice
          on = @on
          choice = Queries::SystemChoices.new.find!(@id)
          action = on ? "os.enable" : "os.disable"
          unless on
            if choice.default?
              SystemGuard.new.refuse(action, @actor, choice, "#{choice.label} is the default for new VMs. Pick another default first, then turn this one off")
            end
            if Queries::SystemChoices.new.offered.none? { |other| other.id != choice.id }
              SystemGuard.new.refuse(action, @actor, choice, "#{choice.label} is the only system turned on. Turn another one on first")
            end
          end
          names = Images.all.select { |image| !image.iso? && OsProfiles.id_for_image(image.name) == choice.id }.map(&.name)
          Hotdish.db.transaction do |conn|
            names.each { |name| conn.exec("UPDATE images SET enabled = ? WHERE name = ?", on ? 1 : 0, name) }
          end
          Audit.record(action, @actor, choice.id, {"label" => choice.label})
          Queries::SystemChoices.new.find!(choice.id)
        end
      end
    end
  end
end
