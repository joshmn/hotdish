require "../network"

module Hotdish
  module Remote
    class Installer
      class Network
        module ReadScript
          def self.build(nic : String) : String
            raise Failure.new("the network card has an odd name (#{nic}), stopping") unless nic.matches?(NIC_FORMAT)
            quoted = Process.quote_posix(nic)
            <<-SH
              S=""
              [ "$(id -u)" = 0 ] || S="sudo -n"
              echo "@@addr"
              ip -j -d addr show dev #{quoted}
              echo "@@route4"
              ip -j -4 route show
              echo "@@route6"
              ip -j -6 route show
              echo "@@dns"
              resolvectl dns #{quoted} 2>/dev/null
              echo "@@resolv"
              cat /run/systemd/resolve/resolv.conf 2>/dev/null
              echo "@@links"
              ip -j -d link show
              echo "@@direct"
              if command -v virsh >/dev/null 2>&1; then
                for d in $($S virsh -c qemu:///system list --all --name 2>/dev/null); do
                  $S virsh -c qemu:///system dumpxml --inactive "$d" 2>/dev/null | grep -Eq "<source dev=['\\"]#{nic}['\\"]" && echo "$d"
                done
              fi
              echo "@@netplan"
              for f in /etc/netplan/*.yaml; do
                [ -f "$f" ] || continue
                echo "@@file $f"
                $S cat "$f"
              done
              exit 0
              SH
          end

          def self.command(nic : String) : String
            "sh -c #{Process.quote_posix(build(nic))}"
          end
        end
      end
    end
  end
end
