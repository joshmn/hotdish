module Hotdish
  module GuestNet
    module Scripts
      NM_ACTIVATE = <<-'BASH'
        set -eu
        mac=$(printf '%s' "$1" | tr 'a-f' 'A-F')
        ours="$2"
        nmcli connection reload
        dev=""
        for path in /sys/class/net/*; do
          if [ -r "$path/address" ] && [ "$(tr 'a-f' 'A-F' < "$path/address")" = "$mac" ]; then dev=$(basename "$path"); fi
        done
        nmcli -g UUID,TYPE connection show | while IFS=: read -r uuid kind; do
          [ "$uuid" = "$ours" ] && continue
          [ "$kind" = "802-3-ethernet" ] || continue
          bound_mac=$(nmcli -g 802-3-ethernet.mac-address connection show "$uuid" | tr -d '\\' | tr 'a-f' 'A-F')
          bound_dev=$(nmcli -g connection.interface-name connection show "$uuid")
          if [ "$bound_mac" = "$mac" ] || { [ -n "$dev" ] && [ "$bound_dev" = "$dev" ]; } || { [ -z "$bound_mac" ] && [ -z "$bound_dev" ]; }; then
            nmcli connection modify "$uuid" connection.autoconnect no
          fi
        done
        if ! nmcli connection up uuid "$ours"; then
          sleep 2
          [ "$(nmcli -g GENERAL.STATE connection show uuid "$ours" 2>/dev/null)" = activated ] || exit 1
          echo "NetworkManager reported an error but the connection is up"
        fi
        BASH

      NM_PRIVATE_UP = <<-'BASH'
        set -eu
        nmcli connection reload
        nmcli connection up id "$1"
        BASH

      NM_PRIVATE_DOWN = <<-'BASH'
        rm -f "$2"
        nmcli connection down id "$1" >/dev/null 2>&1 || true
        nmcli connection reload
        BASH

      UFW_ALLOW = <<-'SH'
        command -v ufw >/dev/null 2>&1 || exit 0
        ufw allow in on "$1" >/dev/null && echo allowed
        SH

      UFW_DENY = <<-'SH'
        command -v ufw >/dev/null 2>&1 || exit 0
        ufw delete allow in on "$1" >/dev/null 2>&1 || true
        SH

      FIREWALLD_TRUST = <<-'SH'
        command -v firewall-cmd >/dev/null 2>&1 || exit 0
        firewall-cmd --state >/dev/null 2>&1 || exit 0
        mac=$(printf '%s' "$1" | tr 'A-F' 'a-f')
        for path in /sys/class/net/*; do
          if [ -r "$path/address" ] && [ "$(cat "$path/address")" = "$mac" ]; then
            firewall-cmd --zone=trusted --change-interface="$(basename "$path")" >/dev/null && echo allowed
          fi
        done
        SH
    end
  end
end
