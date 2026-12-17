module Hotdish
  module Web
    module Forms
      module DefaultsForm
        class Navigation
          def path(card : Forms::SettingsForm::Card) : String
            "/system/defaults/#{card.id}"
          end

          def section_for(card_id : String?) : {String, String, Array(String)}
            SECTIONS.find { |section| section[2].includes?(card_id) } || SECTIONS.first
          end

          def sections(cards : Array(Forms::SettingsForm::Card)) : Array({String, String, Array(Forms::SettingsForm::Card)})
            SECTIONS.map do |(id, label, ids)|
              {id, label, ids.compact_map { |card_id| cards.find { |card| card.id == card_id } }}
            end
          end

          def tabs(current : String?) : Array({String, String, Bool})
            ids = section_for(current)[2]
            Cards.new.groups.select { |card| ids.includes?(card.id) }.map { |card| {TAB_LABELS[card.id]? || card.title, path(card), card.id == current} }
          end

          def status(card : Forms::SettingsForm::Card) : {String, Bool}?
            case card.id
            when "servers"
              {Remote.public? ? "Public address" : "Tailscale", !card.warning.nil?}
            when "limits"
              {Hotdish::VMs::Limits.defaults.none? ? "Off" : "On", false}
            when "snapshots"
              {Hotdish::Snapshots::Policy.defaults.summary, false}
            when "checkins"
              {"Every #{Checkins.heartbeat_seconds} seconds", false}
            when "heavy_jobs"
              {"#{::Hotdish::Jobs::Slots.limit} at once", false}
            when "backups"
              {::Hotdish::Backups::Schedule.default(0_i64).summary.capitalize, false}
            when "hardening"
              {Settings.bool("hardening.auto") ? "Automatic" : "Manual", false}
            when "panel"
              {Settings.bool("panel.public") ? "Public" : "Private", false}
            end
          end
        end
      end
    end
  end
end
