require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module RollbackScript
          def self.build(state : State, timestamp : Int64, bridge : String = BRIDGE_NAME) : String
            backup = Network.backup_dir(timestamp)
            lines = [
              "#!/bin/sh",
              PATH_LINE,
              "B=#{Process.quote_posix(backup)}",
            ]
            state.files.each do |file|
              lines << "[ -e \"$B/#{file}\" ] && mv -f \"$B/#{file}\" \"/etc/netplan/#{file}\""
            end
            lines << "rm -f #{NETPLAN_FILE}"
            lines << "if [ -e \"$B/cloud-init-disable.bak\" ]; then cp -a \"$B/cloud-init-disable.bak\" #{CLOUD_INIT_FLAG}; elif [ -e \"$B/cloud-init-flag-created\" ]; then rm -f #{CLOUD_INIT_FLAG}; fi"
            lines << "rm -f \"$B/cloud-init-disable.bak\" \"$B/cloud-init-flag-created\""
            lines << "rmdir \"$B\" 2>/dev/null"
            lines << "[ \"${HOTDISH_NO_APPLY:-0}\" = 1 ] && exit 0"
            lines << "ip link del #{bridge} 2>/dev/null"
            lines << "netplan apply"
            lines << "exit 0"
            lines.join("\n") + "\n"
          end
        end
      end
    end
  end
end
