module Hotdish
  module VMs
    module Commands
      class SetDefaultSystem
        def initialize(@id : String, @actor : Audit::Actor)
        end

        def call : Systems::Choice
          choice = Queries::SystemChoices.new.find!(@id)
          SystemGuard.new.refuse("os.default", @actor, choice, "#{choice.label} is turned off. Turn it on first, then make it the default") unless choice.enabled?
          previous = Queries::SystemChoices.new.default_id
          Settings.set("vm.image", choice.id)
          Audit.record("os.default", @actor, choice.id, {"label" => choice.label, "previous" => previous})
          Queries::SystemChoices.new.find!(choice.id)
        end
      end
    end
  end
end
