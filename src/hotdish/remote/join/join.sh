#!/usr/bin/env bash
set -euo pipefail

@@SETTINGS@@

LOG=/var/log/hotdish-join.log
WORK=""
STEP_SENT=""

say() {
  printf 'hotdish: %s\n' "$*" 2>/dev/null || true
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG" 2>/dev/null || true
}

cleanup() {
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -rf "$WORK"
  fi
}

panel() {
  local path=$1 out=$2
  shift 2
  local -a flags=(--silent --show-error --fail-with-body --proto '=https' --connect-timeout 20 --max-time 1800 --retry 3 --retry-delay 2 --output "$out")
  if [ "$HD_INSECURE" = 1 ]; then
    flags+=(--insecure)
  fi
  printf 'url = "%s/join/%s%s"\n' "$HD_BASE" "$HD_TOKEN" "$path" | curl --config - "${flags[@]}" "$@"
}

show_reply() {
  local file=$1
  if [ -s "$file" ] && [ "$(stat -c %s "$file")" -lt 4096 ]; then
    while IFS= read -r line; do
      say "$(printf '%s' "$line" | tr -cd '[:print:]')"
    done <"$file"
  fi
}

report() {
  local step=$1 tries=${2:-3} try
  [ "$STEP_SENT" = "$step" ] && return 0
  for ((try = 1; try <= tries; try++)); do
    if panel /progress "$WORK/progress" --data-urlencode "step=$step" --connect-timeout 5 --max-time 15 --retry 0 >/dev/null 2>&1; then
      STEP_SENT=$step
      return 0
    fi
    [ "$try" -lt "$tries" ] && sleep 5
  done
  say "couldn't tell the panel about this step ($step), carrying on. the panel's log may lag behind until it hears from this host again"
  return 0
}

stop() {
  say "$*"
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    report failed 6
  fi
  say "fix that, then run the same command again on this host. it keeps working until the host is added or an hour passes"
  exit 1
}

check_file() {
  local file=$1 expected=$2 label=$3 actual
  actual=$(sha256sum "$file" | cut -d' ' -f1)
  if [ "$actual" != "$expected" ]; then
    stop "the $label the panel sent doesn't match the checksum the panel gave, so nothing was installed"
  fi
}

check_machine() {
  if [ "$(id -u)" -ne 0 ]; then
    printf 'hotdish: run this as root. put sudo in front of bash, the way the panel shows it\n' >&2
    exit 1
  fi
  if [ ! -r /etc/os-release ]; then
    stop "this host has no /etc/os-release, and Hot Dish needs Ubuntu 24.04 or newer"
  fi
  local os_id os_version
  os_id=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"' | head -n 1)
  os_version=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"' | head -n 1)
  os_id=${os_id:-unknown}
  os_version=${os_version:-0}
  if [ "$os_id" != ubuntu ] || ! dpkg --compare-versions "$os_version" ge 24.04; then
    stop "this host runs $os_id $os_version, and Hot Dish needs Ubuntu 24.04 or newer"
  fi
  if [ ! -e /dev/kvm ]; then
    stop "this host has no /dev/kvm, so it can't run VMs at full speed. turn on virtualization (VT-x or AMD-V) in its BIOS. some cloud providers don't allow it at all"
  fi
  local tool
  for tool in curl sha256sum tar systemctl; do
    command -v "$tool" >/dev/null 2>&1 || stop "this host has no $tool. install it and run the command again"
  done
}

detect_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) printf 'amd64' ;;
    aarch64 | arm64) printf 'arm64' ;;
    *) stop "this host is $(uname -m), and Hot Dish only runs on amd64 and arm64" ;;
  esac
}

tailscale_ip() {
  ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1
}

main() {
  trap '' HUP
  check_machine
  local arch host_name on_tailscale=0 name="" remote_sha="" expected bridge ts_key="" key value
  arch=$(detect_arch)
  host_name=$(hostname -s 2>/dev/null || hostname)
  if [ -n "$(tailscale_ip)" ]; then
    on_tailscale=1
  fi

  WORK=$(mktemp -d /var/tmp/hotdish-join.XXXXXX)
  chmod 0700 "$WORK"
  trap cleanup EXIT

  say "starting. a copy of this output goes to $LOG"
  if ! panel /start "$WORK/start" --data-urlencode "hostname=$host_name" --data-urlencode "arch=$arch" --data-urlencode "tailscale=$on_tailscale"; then
    show_reply "$WORK/start"
    say "the panel turned this down, the reason is above"
    exit 1
  fi
  while IFS='=' read -r key value; do
    case "$key" in
      name) [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] && name=$value ;;
      sha256) [[ "$value" =~ ^[0-9a-f]{64}$ ]] && remote_sha=$value ;;
    esac
  done <"$WORK/start"
  [ -n "$name" ] || stop "the panel gave an answer this script doesn't understand"
  if [ "$arch" = "$HD_PANEL_ARCH" ]; then
    expected=$HD_BINARY_SHA
  else
    [ -n "$remote_sha" ] || stop "the panel gave an answer this script doesn't understand"
    expected=$remote_sha
  fi
  say "this host will be called $name in the panel"

  say "downloading Hot Dish ($arch) from the panel"
  panel "/binary?arch=$arch" "$WORK/hotdish" || { show_reply "$WORK/hotdish"; stop "couldn't download Hot Dish from the panel"; }
  check_file "$WORK/hotdish" "$expected" "program"
  chmod 0755 "$WORK/hotdish"
  panel /deploy.tar "$WORK/deploy.tar" || { show_reply "$WORK/deploy.tar"; stop "couldn't download the install files from the panel"; }
  check_file "$WORK/deploy.tar" "$HD_DEPLOY_SHA" "install files"
  local listing
  listing=$(tar -tvf "$WORK/deploy.tar") || stop "couldn't read the install files, stopping"
  if grep -qv '^-' <<<"$listing"; then
    stop "the install files hold something other than plain files, stopping"
  fi
  mkdir -p "$WORK/deploy"
  tar -xmf "$WORK/deploy.tar" -C "$WORK/deploy" --no-same-owner
  say "downloaded and checked"
  report downloaded

  if [ "$HD_CREATE_BRIDGE" = 1 ]; then
    report bridge
    bridge=$("$WORK/hotdish" agent make-bridge) || stop "couldn't set up the network bridge, the reason is above"
    report bridge_done 12
  else
    bridge=$("$WORK/hotdish" agent make-bridge --existing) || stop "this host has no network bridge yet. make a new command on the panel with Create a network bridge ticked, or create br0 yourself"
  fi
  [[ "$bridge" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] || stop "the bridge has an odd name, stopping"
  say "VMs will use the bridge $bridge"

  local -a flags=("${HD_FLAGS[@]}")
  if [ "$on_tailscale" = 1 ]; then
    say "this host is already on Tailscale"
  elif [ "$HD_TAILSCALE" = 1 ]; then
    say "asking the panel for a one-time Tailscale key"
    panel /tailscale-key "$WORK/tskey" --data-urlencode "ask=1" || { show_reply "$WORK/tskey"; stop "couldn't get a Tailscale key from the panel"; }
    ts_key=$(head -n 1 "$WORK/tskey" | tr -d '[:space:]')
    rm -f "$WORK/tskey"
    [[ "$ts_key" =~ ^tskey-[A-Za-z0-9_-]+$ ]] || stop "the panel gave a Tailscale key this script doesn't understand"
  else
    flags+=(--no-tailscale)
  fi

  say "installing, this takes a few minutes"
  report installing
  local status=0
  HOTDISH_NONINTERACTIVE=1 HOTDISH_ENROLL_TOKEN="$HD_ENROLL_TOKEN" TS_AUTHKEY="$ts_key" \
    bash "$WORK/deploy/install.sh" --role agent --binary "$WORK/hotdish" --deploy-dir "$WORK/deploy" \
    --panel "$HD_AGENT_URL" --bridge "$bridge" --no-harden "${flags[@]}" </dev/null 2>&1 | tee -a "$LOG" || status=$?
  if [ "$status" -ne 0 ]; then
    stop "the installer stopped, the output above says why"
  fi
  report installed

  say "waiting up to 2 minutes for $name to connect to the panel"
  local tries=0 state=""
  while [ "$tries" -lt 60 ]; do
    if panel /status "$WORK/status" >/dev/null 2>&1; then
      state=$(head -n 1 "$WORK/status" | tr -cd '[:lower:]')
      if [ "$state" = connected ]; then
        say "done. $name is connected. the panel finishes setting it up now, and you can follow along on its Hosts page"
        return 0
      fi
    fi
    tries=$((tries + 1))
    sleep 2
  done
  say "$name is installed but hasn't connected to the panel yet. it shows up on the Hosts page if it connects later. to see why, run: sudo journalctl -u hotdish -n 50"
  exit 1
}

main "$@"
