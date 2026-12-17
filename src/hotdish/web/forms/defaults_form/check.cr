module Hotdish
  module Web
    module Forms
      module DefaultsForm
        class Check
          def cross_check(all : Array(Forms::SettingsForm::Field), params : Hash(String, String)) : Array(String)
            submitted = Forms::SettingsForm.submitted_values(all, params)
            errors = [] of String
            keys = all.map(&.key)
            if keys.includes?("agent.connect") && submitted["agent.connect"]? == "public" && submitted["agent.public_url"]?.to_s.strip.empty?
              errors << "Public address: enter the address your hosts should use to reach this panel."
            end
            if keys.includes?(Checkins::HEARTBEAT_KEY)
              heartbeat = submitted[Checkins::HEARTBEAT_KEY]?.try(&.to_i?)
              offline = Checkins.offline_seconds
              if heartbeat && heartbeat.to_i64 * Checkins::MISSED > offline
                errors << "Check in every: the Host stopped checking in rule waits #{offline} seconds, and it has to be at least 3 times the check-in time. Pick #{Checkins.most_heartbeat_for(offline)} seconds or less, or raise that rule under Monitoring, then Rules first."
              end
            end
            if keys.includes?(::Hotdish::Isos::FOLDER_SETTING) && (problem = ::Hotdish::Isos.default_folder_problem(submitted[::Hotdish::Isos::FOLDER_SETTING]? || ""))
              errors << "ISO folder: #{Presenters::VMPresenter.sentence(problem)}"
            end
            if keys.includes?("snapshot.frequency")
              Hotdish::Snapshots::Policy.problems(Hotdish::Snapshots::Policy.from_settings(submitted)).each { |message| errors << message }
            end
            return errors unless keys.any?(&.starts_with?("hardening."))
            values = HostHardening::Policy::SETTINGS.to_h { |key, setting| {key, submitted[setting]? || Settings.string(setting)} }
            begin
              values["ssh_allow"] = HostHardening::Policy.normalize("ssh_allow", values["ssh_allow"])
              values["firewall_allow"] = HostHardening::Policy.normalize("firewall_allow", values["firewall_allow"])
              problems = HostHardening::Policy.validate(values)
              sentences = Presenters::VMPresenter.sentences(problems)
              problems.each { |message| errors << "Host hardening: #{sentences[message]}" }
            rescue HostHardening::ChoiceError
            end
            errors
          end
        end
      end
    end
  end
end
