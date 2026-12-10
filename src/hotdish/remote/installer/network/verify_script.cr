require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module VerifyScript
          def self.build(nic : String, bridge : String = BRIDGE_NAME) : String
            raise Failure.new("the network card has an odd name (#{nic}), stopping") unless nic.matches?(NIC_FORMAT)
            [
              "echo @@addr; ip -j addr show dev #{bridge}",
              "echo @@route4; ip -j -4 route show default",
              "echo @@route6; ip -j -6 route show default",
              "echo @@port; ip -j link show dev #{nic}",
              "echo @@bridge; ip -j link show dev #{bridge}",
              "echo @@gateway",
              "gw=$(ip -4 route show default dev #{bridge} | awk '{print $3; exit}')",
              "if [ -n \"$gw\" ]; then echo \"gw $gw\"; if command -v ping >/dev/null 2>&1; then ping -c1 -W2 -I #{bridge} \"$gw\" >/dev/null 2>&1 && echo ping-ok || echo ping-failed; else echo ping-missing; fi; ip -j neigh show \"$gw\" dev #{bridge}; fi",
              "exit 0",
            ].join("; ")
          end

          def self.command(nic : String, bridge : String = BRIDGE_NAME) : String
            "sh -c #{Process.quote_posix(build(nic, bridge))}"
          end
        end
      end
    end
  end
end
