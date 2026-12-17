module Hotdish
  module Web
    module Forms
      module DefaultsForm
        class AfterSave
          def after_save(changed : Array(String), changes : Hash(String, {String, String}) = {} of String => {String, String}) : Array(String)
            notes = [] of String
            if changed.includes?(Checkins::HEARTBEAT_KEY) || changed.includes?(Checkins::SAMPLE_KEY)
              changes[Checkins::HEARTBEAT_KEY]?.try { |pair| Checkins.changed(Checkins.clamp_heartbeat(pair[0].to_i?)) }
              Remote.checkins_changed.call
              notes << "Connected hosts switch to the new timing now."
            end
            if changed.includes?(::Hotdish::Jobs::Slots::SETTING)
              Remote.checkins_changed.call
              notes << "Jobs already waiting start as soon as the new limit allows."
            end
            ::Hotdish::Backups::Store.defaults_changed(changed)
            if changed.any? { |key| BackupDefaults::KEYS.includes?(key) }
              count = ::Hotdish::Backups::Store.vms_using_defaults
              notes << "#{count} #{count == 1 ? "VM uses" : "VMs use"} the defaults for some or all of #{count == 1 ? "its" : "their"} backup settings and #{count == 1 ? "follows" : "follow"} the change." if count > 0
            end
            if changed.includes?("agent.public_url") || changed.includes?("agent.connect")
              url = Settings.string("agent.public_url").strip
              Remote.remember_public_name(url) unless url.empty?
            end
            if changed.includes?("agent.connect")
              if moved = Remote.listener_restart.call
                notes << "Hosts now connect on #{moved}."
              end
              port = Remote.split_address(Remote.listen_address)[1] rescue Remote::DEFAULT_PORT
              notes << "The firewall on the panel's machine still blocks port #{port}, see the Host connection tab." if Remote.firewall_blocks_agent_port?(port)
            end
            if changed.any?(&.starts_with?("snapshot."))
              custom = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM snapshot_schedules", as: Int64)
              notes << "#{custom} #{custom == 1 ? "VM has its own snapshot schedule and keeps" : "VMs have their own snapshot schedule and keep"} what #{custom == 1 ? "it" : "they"} changed." if custom > 0
            end
            if changed.any?(&.starts_with?("hardening.")) && !changed.all?(&.in?("hardening.auto", "hardening.tailscale_ssh"))
              count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE hardened_at IS NOT NULL AND (unhardened_at IS NULL OR hardened_at >= unhardened_at)", as: Int64)
              if count > 0
                notes << "#{count} hardened #{count == 1 ? "host keeps" : "hosts keep"} #{count == 1 ? "its" : "their"} current settings until you press Save and apply under Security on #{count == 1 ? "its" : "each one's"} Maintenance tab."
              end
            end
            notes
          end
        end
      end
    end
  end
end
