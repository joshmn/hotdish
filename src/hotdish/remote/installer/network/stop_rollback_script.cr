require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module StopRollbackScript
          def self.build : String
            "systemctl stop #{ROLLBACK_UNIT}.timer 2>/dev/null; systemctl stop #{ROLLBACK_UNIT}.service 2>/dev/null; rm -f #{ROLLBACK_PATH} && ! systemctl is-active --quiet #{ROLLBACK_UNIT}.timer"
          end
        end
      end
    end
  end
end
