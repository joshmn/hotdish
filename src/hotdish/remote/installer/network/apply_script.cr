require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module ApplyScript
          def self.build(state : State, timestamp : Int64, stage : String, bridge : String = BRIDGE_NAME) : String
            backup = Network.backup_dir(timestamp)
            q = ->(text : String) { Process.quote_posix(text) }
            lines = [
              "#!/bin/sh",
              PATH_LINE,
              "B=#{q.call(backup)}",
              "STAGE=#{q.call(stage)}",
              "restore() { HOTDISH_NO_APPLY=1 sh \"$STAGE/rollback.sh\"; rm -f #{ROLLBACK_PATH}; }",
              "must() { \"$@\" || { echo \"hotdish: that step failed, putting the network files back: $*\" >&2; restore; exit 1; }; }",
              "must install -d -m 0700 \"$B\"",
              "must install -m 0700 \"$STAGE/rollback.sh\" #{ROLLBACK_PATH}",
              "if [ -d /etc/cloud ]; then if [ -e #{CLOUD_INIT_FLAG} ]; then must cp -a #{CLOUD_INIT_FLAG} \"$B/cloud-init-disable.bak\"; else must touch \"$B/cloud-init-flag-created\"; fi; fi",
            ]
            state.files.each do |file|
              lines << "must mv \"/etc/netplan/#{file}\" \"$B/#{file}\""
            end
            lines << "must install -m 0600 \"$STAGE/bridge.yaml\" #{NETPLAN_FILE}"
            lines << "if [ -d /etc/cloud ] && [ ! -e #{CLOUD_INIT_FLAG} ]; then must install -d -m 0755 /etc/cloud/cloud.cfg.d; must install -m 0644 \"$STAGE/cloud-init.cfg\" #{CLOUD_INIT_FLAG}; fi"
            lines << "must netplan generate"
            lines << "must systemd-run --quiet --unit=#{ROLLBACK_UNIT} --on-active=#{ROLLBACK_SECONDS} /bin/sh #{ROLLBACK_PATH}"
            lines << "systemd-run --quiet --unit=#{APPLY_UNIT} --on-active=#{APPLY_DELAY} \"$(command -v netplan)\" apply || { systemctl stop #{ROLLBACK_UNIT}.timer #{ROLLBACK_UNIT}.service; restore; echo \"hotdish: couldn't schedule the network change\" >&2; exit 1; }"
            lines << "echo #{SCHEDULED_MARKER}"
            lines.join("\n") + "\n"
          end
        end
      end
    end
  end
end
