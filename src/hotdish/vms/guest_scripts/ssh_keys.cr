module Hotdish
  module VMs
    module GuestScripts
      module SSHKeys
        AUTHORIZE = <<-'BASH'
          set -euo pipefail
          user="$1"
          key="$2"
          blob="$3"
          home=$(getent passwd "$user" | cut -d: -f6)
          if [ -z "$home" ]; then echo "no such user: $user" >&2; exit 1; fi
          group=$(id -gn "$user")
          install -d -m 700 -o "$user" -g "$group" "$home/.ssh"
          file="$home/.ssh/authorized_keys"
          touch "$file"
          if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then printf '\n' >> "$file"; fi
          if ! awk -v blob="$blob" 'BEGIN { found = 1 } { line = " " $0 " "; if (index(line, " " blob " ") > 0) found = 0 } END { exit found }' "$file"; then
            printf '%s\n' "$key" >> "$file"
          fi
          chown "$user:$group" "$file"
          chmod 600 "$file"
          BASH

        REVOKE = <<-'BASH'
          set -euo pipefail
          user="$1"
          blob="$2"
          home=$(getent passwd "$user" | cut -d: -f6)
          if [ -z "$home" ]; then echo "no such user: $user" >&2; exit 1; fi
          file="$home/.ssh/authorized_keys"
          if [ ! -f "$file" ]; then exit 0; fi
          tmp=$(mktemp)
          awk -v blob="$blob" '{ line = " " $0 " "; if (index(line, " " blob " ") == 0) print }' "$file" > "$tmp"
          cat "$tmp" > "$file"
          rm -f "$tmp"
          BASH

        ADD_PANEL_KEY = <<-'SH'
          set -e
          home=$(getent passwd "$1" | cut -d: -f6)
          [ -n "$home" ] || exit 3
          key=$(cat)
          install -d -m 700 -o "$1" -g "$(id -gn "$1")" "$home/.ssh"
          touch "$home/.ssh/authorized_keys"
          grep -qxF "$key" "$home/.ssh/authorized_keys" || printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
          chown "$1:$(id -gn "$1")" "$home/.ssh/authorized_keys"
          chmod 600 "$home/.ssh/authorized_keys"
          SH
      end
    end
  end
end
