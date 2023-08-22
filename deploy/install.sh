#!/usr/bin/env bash
set -euo pipefail

REPO="joshmn/hotdish"
API="https://api.github.com"
MINISIGN_PUBLIC_KEY="RWQ_REPLACE_WITH_YOUR_MINISIGN_PUBLIC_KEY"

BIN_PATH=/usr/local/bin/hotdish
LIB_DIR=/usr/local/lib/hotdish
HELPER_PATH="$LIB_DIR/hotdish-helper"
ETC_DIR=/etc/hotdish
STATE_DIR=/var/lib/hotdish
CONTROLLER_DIR="$STATE_DIR/controller"
HOST_DIR="$STATE_DIR/host"
UNIT_PATH=/etc/systemd/system/hotdish.service
SUDOERS_PATH=/etc/sudoers.d/hotdish
CONFIRM_FILE=/run/hotdish-confirm
IMAGE_BASE="https://cloud-images.ubuntu.com/jammy/current"

ROLE=all
HARDEN=1
IMPORT_FILE=""
IMPORT_S3=0
RECOVERY_KIT=""
BRIDGE=""
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
VERSION=""
BINARY_OVERRIDE=""
DEPLOY_DIR_OVERRIDE=""
ALLOW_NO_KVM=0
CONFIRM_OOB=0
PANEL_URL=""
ENROLL_TOKEN=""
TS_AUTH_KEY="${TS_AUTHKEY:-}"
LISTEN="127.0.0.1"
PORT=8040

WORK_DIR=""
ARCH=""
BINARY_CHANGED=0
UNIT_CHANGED=0
ADMIN_PASSWORD=""
REINSTALL=0

log() {
  printf 'hotdish: %s\n' "$*"
}

warn() {
  printf 'hotdish: warning, %s\n' "$*" >&2
}

die() {
  printf 'hotdish: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'TEXT'
usage: install.sh [options]

  --role all|controller|agent   what this machine does, default all
  --bridge name                 host bridge the vms attach to
  --github-token token          github token for the private repo, or set GITHUB_TOKEN
  --version vX.Y.Z              install a specific release instead of the latest
  --no-harden                   skip ssh lockdown, firewall, sysctl and journald changes
  --confirm-oob                 you have ipmi or a rescue console, so skip the question
  --import file                 panel: restore a hotdish export
  --import-from-s3              panel: restore the latest nightly database backup
  --recovery-kit file           recovery kit for --import-from-s3
  --panel url                   agent: the panel's agent address, like https://panel.ts.net:8041
  --enroll-token token          agent: the one-time token from the panel
  --tailscale-auth-key key      join tailscale with this key if the host isn't on it yet
  --listen address              panel listen address, default 127.0.0.1
  --port number                 panel port, default 8040
  --allow-no-kvm                go on without /dev/kvm, vms run emulated and slow
  --binary file                 use a local binary instead of downloading one
  --deploy-dir dir              use a local deploy directory instead of the release bundle
  -h, --help                    this text
TEXT
}

have_tty() {
  (exec </dev/tty) 2>/dev/null
}

ask() {
  local ask_var=$1 ask_question=$2 ask_default=${3:-} ask_reply=""
  if have_tty; then
    if [ -n "$ask_default" ]; then
      read -r -p "$ask_question [$ask_default]: " ask_reply </dev/tty || true
    else
      read -r -p "$ask_question: " ask_reply </dev/tty || true
    fi
  fi
  printf -v "$ask_var" '%s' "${ask_reply:-$ask_default}"
}

ask_secret() {
  local ask_var=$1 ask_question=$2 ask_reply=""
  if have_tty; then
    read -r -s -p "$ask_question: " ask_reply </dev/tty || true
    printf '\n' >&2
  fi
  printf -v "$ask_var" '%s' "$ask_reply"
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --role) ROLE=${2:-}; shift 2 ;;
      --no-harden) HARDEN=0; shift ;;
      --import) IMPORT_FILE=${2:-}; shift 2 ;;
      --import-from-s3) IMPORT_S3=1; shift ;;
      --recovery-kit) RECOVERY_KIT=${2:-}; shift 2 ;;
      --bridge) BRIDGE=${2:-}; shift 2 ;;
      --github-token) GITHUB_TOKEN=${2:-}; shift 2 ;;
      --version) VERSION=${2:-}; shift 2 ;;
      --binary) BINARY_OVERRIDE=${2:-}; shift 2 ;;
      --deploy-dir) DEPLOY_DIR_OVERRIDE=${2:-}; shift 2 ;;
      --allow-no-kvm) ALLOW_NO_KVM=1; shift ;;
      --confirm-oob) CONFIRM_OOB=1; shift ;;
      --panel) PANEL_URL=${2:-}; shift 2 ;;
      --enroll-token) ENROLL_TOKEN=${2:-}; shift 2 ;;
      --tailscale-auth-key) TS_AUTH_KEY=${2:-}; shift 2 ;;
      --listen) LISTEN=${2:-}; shift 2 ;;
      --port) PORT=${2:-}; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; die "unknown option $1" ;;
    esac
  done
  case "$ROLE" in
    all | controller | agent) ;;
    *) die "role must be all, controller or agent" ;;
  esac
  [[ "$PORT" =~ ^[0-9]+$ ]] || die "port has to be a number"
  if [ "$IMPORT_S3" -eq 1 ] && [ -z "$RECOVERY_KIT" ]; then
    die "--import-from-s3 needs --recovery-kit too"
  fi
  if [ -n "$IMPORT_FILE" ] || [ "$IMPORT_S3" -eq 1 ]; then
    [ "$ROLE" != agent ] || die "imports only work on the panel, not on an agent"
  fi
  if [ -n "$IMPORT_FILE" ] && [ ! -f "$IMPORT_FILE" ]; then
    die "can't find $IMPORT_FILE"
  fi
  if [ -n "$RECOVERY_KIT" ] && [ ! -f "$RECOVERY_KIT" ]; then
    die "can't find $RECOVERY_KIT"
  fi
  if [ -n "$BINARY_OVERRIDE" ] && [ ! -f "$BINARY_OVERRIDE" ]; then
    die "can't find $BINARY_OVERRIDE"
  fi
  if [ -n "$DEPLOY_DIR_OVERRIDE" ] && [ ! -d "$DEPLOY_DIR_OVERRIDE" ]; then
    die "$DEPLOY_DIR_OVERRIDE isn't a directory"
  fi
}

runs_host() {
  [ "$ROLE" = all ] || [ "$ROLE" = agent ]
}

runs_controller() {
  [ "$ROLE" = all ] || [ "$ROLE" = controller ]
}

cleanup() {
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
}

preflight() {
  log "checking this machine"
  [ "$(id -u)" -eq 0 ] || die "run this as root, sudo is fine"
  [ -r /etc/os-release ] || die "can't read /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = ubuntu ] || die "hotdish needs ubuntu 22.04 or newer, this is ${ID:-something unknown}"
  dpkg --compare-versions "${VERSION_ID:-0}" ge 22.04 || die "hotdish needs ubuntu 22.04 or newer, this is ${VERSION_ID:-an unknown version}"
  ARCH=$(dpkg --print-architecture)
  case "$ARCH" in
    amd64 | arm64) ;;
    *) die "hotdish only ships amd64 and arm64 builds, and this is $ARCH" ;;
  esac
  if runs_host; then
    if [ ! -e /dev/kvm ]; then
      if [ "$ALLOW_NO_KVM" -eq 1 ]; then
        warn "/dev/kvm is missing, so vms will run emulated, and slow"
      else
        die "no /dev/kvm. turn on virtualization in the bios, use --role panel if this machine won't run vms, or pass --allow-no-kvm"
      fi
    fi
  fi
  command -v systemctl >/dev/null 2>&1 || die "hotdish needs systemd"
  log "ubuntu ${VERSION_ID} on $ARCH, role $ROLE"
}

package_installed() {
  [ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null || true)" = "ii " ]
}

install_packages() {
  local -a wanted=(ca-certificates curl jq openssh-client openssh-server tar zstd age minisign acl nftables)
  local -a missing=()
  local package
  if runs_host; then
    wanted+=(libvirt-daemon-system libvirt-clients virtinst qemu-utils cloud-image-utils xorriso util-linux smartmontools unattended-upgrades chrony iptables ebtables dnsmasq-base apparmor)
    if [ "$ARCH" = arm64 ]; then
      wanted+=(qemu-system-arm qemu-efi-aarch64)
    else
      wanted+=(qemu-system-x86)
    fi
  fi
  for package in "${wanted[@]}"; do
    package_installed "$package" || missing+=("$package")
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    log "all the packages are already here"
    return
  fi
  log "installing ${missing[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq "${missing[@]}"
}

gh_get() {
  curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "$API$1"
}

gh_download() {
  curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -o "$2" "$API/repos/$REPO/releases/assets/$1"
}

resolve_token() {
  if [ -z "$GITHUB_TOKEN" ] && [ -s "$ETC_DIR/github-token" ]; then
    GITHUB_TOKEN=$(tr -d '[:space:]' <"$ETC_DIR/github-token")
  fi
  if [ -z "$GITHUB_TOKEN" ]; then
    ask_secret GITHUB_TOKEN "github token with read access to $REPO"
  fi
  [ -n "$GITHUB_TOKEN" ] || die "a github token is required, pass --github-token or set GITHUB_TOKEN"
}

save_token() {
  install -d -m 0750 -o root -g root "$ETC_DIR"
  if [ ! -f "$ETC_DIR/github-token" ] || [ "$(cat "$ETC_DIR/github-token")" != "$GITHUB_TOKEN" ]; then
    (umask 077 && printf '%s\n' "$GITHUB_TOKEN" >"$ETC_DIR/github-token")
    log "saved the github token to $ETC_DIR/github-token"
  fi
  chmod 0600 "$ETC_DIR/github-token"
  chown root:root "$ETC_DIR/github-token"
}

verify_signature() {
  local file=$1 signature=$2
  case "$MINISIGN_PUBLIC_KEY" in
    RWQ_REPLACE*) die "the pinned minisign public key in this script is still the placeholder, put your real key in MINISIGN_PUBLIC_KEY" ;;
  esac
  minisign -V -q -m "$file" -x "$signature" -P "$MINISIGN_PUBLIC_KEY" || die "signature check failed for $(basename "$file"), not installing"
}

verify_checksum() {
  local file=$1 name=$2 sums=$3 expected actual
  expected=$(awk -v name="$name" '{ n = $2; sub(/^\*/, "", n); if (n == name) print $1 }' "$sums" | head -n 1)
  [ -n "$expected" ] || die "SHA256SUMS doesn't list $name"
  actual=$(sha256sum "$file" | awk '{print $1}')
  [ "$expected" = "$actual" ] || die "$name doesn't match its checksum, not installing"
}

installed_version() {
  if [ -x "$BIN_PATH" ]; then
    "$BIN_PATH" version 2>/dev/null || true
  fi
}

fetch_release() {
  WORK_DIR=$(mktemp -d /tmp/hotdish-install.XXXXXX)
  chmod 0700 "$WORK_DIR"
  DEPLOY_DIR="$WORK_DIR/deploy"
  mkdir -p "$DEPLOY_DIR"
  NEW_BINARY="$WORK_DIR/hotdish"

  if [ -n "$BINARY_OVERRIDE" ]; then
    log "using the local binary $BINARY_OVERRIDE, so no signature check"
    cp "$BINARY_OVERRIDE" "$NEW_BINARY"
  fi
  if [ -n "$DEPLOY_DIR_OVERRIDE" ]; then
    log "using the local deploy files in $DEPLOY_DIR_OVERRIDE, so no signature check"
    cp -r "$DEPLOY_DIR_OVERRIDE"/. "$DEPLOY_DIR"/
  fi
  if [ -n "$BINARY_OVERRIDE" ] && [ -n "$DEPLOY_DIR_OVERRIDE" ]; then
    return
  fi

  resolve_token
  save_token
  local release tag path asset id
  if [ -n "$VERSION" ]; then
    path="/repos/$REPO/releases/tags/$VERSION"
  else
    path="/repos/$REPO/releases/latest"
  fi
  release=$(gh_get "$path") || die "github wouldn't give up the release. check that the token can read $REPO"
  tag=$(printf '%s' "$release" | jq -r '.tag_name')
  log "release $tag"

  local sums="$WORK_DIR/SHA256SUMS"
  id=$(printf '%s' "$release" | jq -r '.assets[] | select(.name == "SHA256SUMS") | .id')
  [ -n "$id" ] || die "release $tag has no SHA256SUMS"
  gh_download "$id" "$sums"

  if [ -z "$BINARY_OVERRIDE" ]; then
    asset="hotdish-linux-$ARCH"
    if [ "$(installed_version)" = "${tag#v}" ] && [ "$REINSTALL" -eq 0 ]; then
      log "hotdish ${tag#v} is already installed, so the binary stays"
    else
      fetch_asset "$release" "$asset" "$NEW_BINARY" "$sums"
    fi
  fi
  if [ -z "$DEPLOY_DIR_OVERRIDE" ]; then
    fetch_asset "$release" "hotdish-deploy.tar.gz" "$WORK_DIR/hotdish-deploy.tar.gz" "$sums"
    tar -xzf "$WORK_DIR/hotdish-deploy.tar.gz" -C "$DEPLOY_DIR"
  fi
}

fetch_asset() {
  local release=$1 name=$2 target=$3 sums=$4 id signature_id
  id=$(printf '%s' "$release" | jq -r --arg name "$name" '.assets[] | select(.name == $name) | .id')
  signature_id=$(printf '%s' "$release" | jq -r --arg name "$name.minisig" '.assets[] | select(.name == $name) | .id')
  [ -n "$id" ] || die "the release has no $name asset"
  [ -n "$signature_id" ] || die "the release has no $name.minisig asset"
  log "downloading $name"
  gh_download "$id" "$target"
  gh_download "$signature_id" "$target.minisig"
  verify_checksum "$target" "$name" "$sums"
  verify_signature "$target" "$target.minisig"
  log "$name matches its checksum and the signature verifies"
}

ensure_group_member() {
  local group=$1
  if getent group "$group" >/dev/null 2>&1; then
    if ! id -nG hotdish | tr ' ' '\n' | grep -qx "$group"; then
      usermod -aG "$group" hotdish
      log "added hotdish to $group"
    fi
  fi
}

ensure_dir() {
  local mode=$1 owner=$2 path=$3
  install -d -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$path"
}

create_user_and_dirs() {
  if ! getent passwd hotdish >/dev/null 2>&1; then
    useradd --system --home-dir "$STATE_DIR" --no-create-home --shell /usr/sbin/nologin --user-group hotdish
    log "created the hotdish user"
  fi
  if runs_host; then
    ensure_group_member libvirt
    ensure_group_member kvm
  fi
  ensure_group_member systemd-journal

  ensure_dir 0755 root:root "$STATE_DIR"
  ensure_dir 0750 root:hotdish "$ETC_DIR"
  if runs_controller; then
    ensure_dir 0700 hotdish:hotdish "$CONTROLLER_DIR"
    ensure_dir 0700 hotdish:hotdish "$CONTROLLER_DIR/keys"
    ensure_dir 0750 hotdish:hotdish "$CONTROLLER_DIR/backups"
    ensure_dir 0750 hotdish:hotdish "$CONTROLLER_DIR/recordings"
    if [ ! -s "$ETC_DIR/secret.key" ]; then
      (umask 077 && head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$ETC_DIR/secret.key" && printf '\n' >>"$ETC_DIR/secret.key")
      log "generated the secret key in $ETC_DIR/secret.key"
    fi
    chown hotdish:hotdish "$ETC_DIR/secret.key"
    chmod 0600 "$ETC_DIR/secret.key"
  fi
  if runs_host; then
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/disks"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/images"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/seeds"
    ensure_dir 0750 hotdish:hotdish "$HOST_DIR/scratch"
    ensure_dir 0750 hotdish:hotdish "$HOST_DIR/console"
    ensure_dir 0700 hotdish:hotdish "$HOST_DIR/keys"
    local mounted
    mounted=$(findmnt -no TARGET --target "$HOST_DIR" 2>/dev/null || echo /)
    if [ "$mounted" = "/" ]; then
      warn "$HOST_DIR is on the root filesystem, so a full vm store fills /. give it its own lv or partition"
    else
      log "$HOST_DIR is on $mounted"
    fi
  fi
  write_config
}

write_config() {
  if [ ! -f "$ETC_DIR/config.yml" ]; then
    {
      printf 'listen: %s\n' "$LISTEN"
      printf 'port: %s\n' "$PORT"
      printf 'role: %s\n' "$ROLE"
      printf 'host_driver: local\n'
      if [ "$ROLE" = agent ] && [ -n "$PANEL_URL" ]; then
        printf 'panel_url: %s\n' "$PANEL_URL"
      fi
    } >"$ETC_DIR/config.yml"
    chown root:hotdish "$ETC_DIR/config.yml"
    chmod 0640 "$ETC_DIR/config.yml"
    log "wrote $ETC_DIR/config.yml"
    return
  fi
  if ! grep -Eq "^role: $ROLE\$" "$ETC_DIR/config.yml"; then
    warn "$ETC_DIR/config.yml already has a role other than $ROLE, leaving it as is"
  fi
  LISTEN=$(awk '/^listen:/ {print $2}' "$ETC_DIR/config.yml" | head -n 1)
  PORT=$(awk '/^port:/ {print $2}' "$ETC_DIR/config.yml" | head -n 1)
  LISTEN=${LISTEN:-127.0.0.1}
  PORT=${PORT:-8040}
}

install_file() {
  local mode=$1 owner=$2 source=$3 target=$4
  if [ -f "$target" ] && cmp -s "$source" "$target"; then
    chmod "$mode" "$target"
    chown "$owner" "$target"
    return 1
  fi
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$source" "$target"
  return 0
}

install_helper() {
  [ -f "$DEPLOY_DIR/hotdish-helper" ] || die "no hotdish-helper in the deploy files"
  [ -f "$DEPLOY_DIR/sudoers" ] || die "no sudoers file in the deploy files"
  ensure_dir 0755 root:root "$LIB_DIR"
  if install_file 0755 root:root "$DEPLOY_DIR/hotdish-helper" "$HELPER_PATH"; then
    log "installed the root helper"
  else
    log "the root helper is current"
  fi
  local candidate="$WORK_DIR/sudoers.check"
  cp "$DEPLOY_DIR/sudoers" "$candidate"
  chmod 0440 "$candidate"
  visudo -cf "$candidate" >/dev/null || die "visudo rejected the sudoers line, not installing it"
  if install_file 0440 root:root "$candidate" "$SUDOERS_PATH"; then
    log "installed the sudoers line"
  else
    log "the sudoers line is current"
  fi
}

set_key_value() {
  local file=$1 key=$2 value=$3
  touch "$file"
  if grep -Eq "^${key}=" "$file"; then
    if ! grep -Eq "^${key}=${value}\$" "$file"; then
      sed -i -E "s|^${key}=.*|${key}=${value}|" "$file"
    fi
  else
    printf '%s=%s\n' "$key" "$value" >>"$file"
  fi
}

configure_libvirt_and_patching() {
  local line key value changed=0 before
  before=$(cksum /etc/default/libvirt-guests 2>/dev/null || true)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=${line%%=*}
    value=${line#*=}
    set_key_value /etc/default/libvirt-guests "$key" "$value"
  done <"$DEPLOY_DIR/libvirt-guests"
  if [ "$before" != "$(cksum /etc/default/libvirt-guests)" ]; then
    changed=1
  fi
  [ "$changed" -eq 0 ] || log "set libvirt-guests to shut vms down cleanly on reboot"
  systemctl enable libvirt-guests.service >/dev/null 2>&1 || true
  systemctl enable --now libvirtd.service >/dev/null 2>&1 || systemctl enable --now libvirtd.socket >/dev/null 2>&1 || true

  local auto=/etc/apt/apt.conf.d/20auto-upgrades
  local auto_content='APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";'
  if [ ! -f "$auto" ] || [ "$(cat "$auto")" != "$auto_content" ]; then
    printf '%s\n' "$auto_content" >"$auto"
    log "turned on unattended security upgrades"
  fi
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
  systemctl enable --now chrony.service >/dev/null 2>&1 || true

  if [ -f /etc/apparmor.d/usr.sbin.virtlogd ]; then
    local local_rules=/etc/apparmor.d/local/usr.sbin.virtlogd rule="$HOST_DIR/console/** rwk,"
    mkdir -p /etc/apparmor.d/local
    if ! grep -qxF "$rule" "$local_rules" 2>/dev/null; then
      printf '%s\n' "$rule" >>"$local_rules"
      apparmor_parser -r /etc/apparmor.d/usr.sbin.virtlogd 2>/dev/null || warn "couldn't reload the virtlogd apparmor profile"
      log "let virtlogd write console logs under $HOST_DIR/console"
    fi
  fi
}

detect_bridges() {
  ip -j link show type bridge 2>/dev/null | jq -r '.[].ifname' | grep -Ev '^(virbr|docker|br-[0-9a-f]{12}|lxcbr|podman)' || true
}

choose_bridge() {
  runs_host || return 0
  local -a bridges=()
  local name
  while IFS= read -r name; do
    [ -n "$name" ] && bridges+=("$name")
  done < <(detect_bridges)

  if [ -n "$BRIDGE" ]; then
    ip link show "$BRIDGE" >/dev/null 2>&1 || die "there's no bridge called $BRIDGE on this host"
    log "using bridge $BRIDGE"
    return
  fi
  if [ "${#bridges[@]}" -eq 0 ]; then
    die "no bridge found. vms attach to a bridge on the host's network, so create one with netplan and run this again with --bridge name"
  fi
  if [ "${#bridges[@]}" -eq 1 ]; then
    BRIDGE=${bridges[0]}
    if have_tty; then
      ask BRIDGE "found the bridge ${bridges[0]}, put vms on it" "${bridges[0]}"
    fi
  else
    log "bridges found: ${bridges[*]}"
    ask BRIDGE "which bridge should vms use" "${bridges[0]}"
  fi
  ip link show "$BRIDGE" >/dev/null 2>&1 || die "there's no bridge called $BRIDGE on this host"
  log "using bridge $BRIDGE"
}

install_binary() {
  if [ ! -f "$NEW_BINARY" ]; then
    log "keeping the installed binary"
    return
  fi
  if [ -f "$BIN_PATH" ] && cmp -s "$NEW_BINARY" "$BIN_PATH"; then
    log "the binary is already current"
    return
  fi
  install -m 0755 -o root -g root "$NEW_BINARY" "$BIN_PATH.new"
  mv -f "$BIN_PATH.new" "$BIN_PATH"
  BINARY_CHANGED=1
  log "installed $BIN_PATH $("$BIN_PATH" version 2>/dev/null || true)"
}

fetch_cloud_image() {
  runs_host || return 0
  local name="jammy-server-cloudimg-$ARCH.img"
  local target="$HOST_DIR/images/$name"
  local sums="$WORK_DIR/image-SHA256SUMS" expected actual
  curl -fsSL -o "$sums" "$IMAGE_BASE/SHA256SUMS" || die "couldn't download the ubuntu image checksums"
  expected=$(awk -v name="$name" '{ n = $2; sub(/^\*/, "", n); if (n == name) print $1 }' "$sums" | head -n 1)
  [ -n "$expected" ] || die "the ubuntu checksum file doesn't list $name"
  if [ -f "$target" ]; then
    actual=$(sha256sum "$target" | awk '{print $1}')
    if [ "$actual" = "$expected" ]; then
      log "the ubuntu image is current"
      return
    fi
    log "the ubuntu image is out of date, fetching a new one"
  fi
  log "downloading $name"
  curl -fSL --progress-bar -o "$target.part" "$IMAGE_BASE/$name"
  actual=$(sha256sum "$target.part" | awk '{print $1}')
  if [ "$actual" != "$expected" ]; then
    rm -f "$target.part"
    die "checksum mismatch for $name"
  fi
  mv -f "$target.part" "$target"
  chown hotdish:hotdish "$target"
  chmod 0644 "$target"
  log "the ubuntu image is downloaded and checks out"
}

tailscale_running() {
  command -v tailscale >/dev/null 2>&1 && [ "$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty')" = "Running" ]
}

join_tailscale() {
  if tailscale_running; then
    log "tailscale is up, ip $(tailscale ip -4 2>/dev/null | head -n 1)"
    return
  fi
  if ! command -v tailscale >/dev/null 2>&1; then
    log "installing tailscale"
    curl -fsSL -o "$WORK_DIR/tailscale-install.sh" https://tailscale.com/install.sh
    sh "$WORK_DIR/tailscale-install.sh"
  fi
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
  if [ -z "$TS_AUTH_KEY" ]; then
    ask_secret TS_AUTH_KEY "tailscale auth key, blank to log in with a browser link"
  fi
  if [ -n "$TS_AUTH_KEY" ]; then
    tailscale up --auth-key="$TS_AUTH_KEY"
  else
    have_tty || die "no tailscale auth key and no terminal, pass --tailscale-auth-key"
    tailscale up
  fi
  tailscale_running || die "tailscale didn't come up"
  log "joined tailscale, ip $(tailscale ip -4 2>/dev/null | head -n 1)"
}

run_as_hotdish() {
  runuser -u hotdish -- "$@"
}

import_state() {
  runs_controller || return 0
  [ -n "$IMPORT_FILE" ] || [ "$IMPORT_S3" -eq 1 ] || return 0
  if [ -f "$CONTROLLER_DIR/hotdish.db" ]; then
    log "a database already exists, so the import is skipped"
    return
  fi
  local passphrase=""
  ask_secret passphrase "passphrase for the export or recovery kit"
  [ -n "$passphrase" ] || die "a passphrase is required for the import"
  if [ -n "$IMPORT_FILE" ]; then
    local staged
    staged=$(mktemp "$CONTROLLER_DIR/import.XXXXXX")
    cp "$IMPORT_FILE" "$staged"
    chown hotdish:hotdish "$staged"
    printf '%s\n' "$passphrase" | run_as_hotdish "$BIN_PATH" import "$staged" --passphrase-stdin || { rm -f "$staged"; die "the import failed"; }
    rm -f "$staged"
  else
    local staged
    staged=$(mktemp "$CONTROLLER_DIR/kit.XXXXXX")
    cp "$RECOVERY_KIT" "$staged"
    chown hotdish:hotdish "$staged"
    local var
    for var in HOTDISH_S3_ENDPOINT HOTDISH_S3_REGION HOTDISH_S3_BUCKET HOTDISH_S3_PREFIX HOTDISH_S3_ACCESS_KEY; do
      if [ -z "${!var:-}" ]; then
        ask "$var" "$var"
      fi
      export "${var?}"
    done
    if [ -z "${HOTDISH_S3_SECRET_KEY:-}" ]; then
      ask_secret HOTDISH_S3_SECRET_KEY "HOTDISH_S3_SECRET_KEY"
    fi
    export HOTDISH_S3_SECRET_KEY
    printf '%s\n' "$passphrase" | runuser -u hotdish -w HOTDISH_S3_ENDPOINT,HOTDISH_S3_REGION,HOTDISH_S3_BUCKET,HOTDISH_S3_PREFIX,HOTDISH_S3_ACCESS_KEY,HOTDISH_S3_SECRET_KEY,HOTDISH_S3_PATH_STYLE -- "$BIN_PATH" import --from-s3 --recovery-kit "$staged" --passphrase-stdin || { rm -f "$staged"; die "the import failed"; }
    rm -f "$staged"
  fi
  log "imported the panel state"
}

create_admin() {
  [ "$ROLE" = all ] || return 0
  [ -z "$IMPORT_FILE" ] && [ "$IMPORT_S3" -eq 0 ] || return 0
  local output
  ADMIN_PASSWORD=$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
  if output=$(printf '%s\n' "$ADMIN_PASSWORD" | run_as_hotdish "$BIN_PATH" admin create admin --password-stdin 2>&1); then
    log "created the admin user"
    log "admin username: admin"
    log "admin password: $ADMIN_PASSWORD"
    log "that password is shown once, two factor setup is forced on first login"
  elif printf '%s' "$output" | grep -q 'already taken'; then
    ADMIN_PASSWORD=""
    log "the admin user already exists"
  else
    ADMIN_PASSWORD=""
    die "couldn't create the admin user: $output"
  fi
}

store_bridge() {
  [ "$ROLE" = all ] || return 0
  [ -n "$BRIDGE" ] || return 0
  run_as_hotdish "$BIN_PATH" setting set host.bridge "$BRIDGE" >/dev/null
  log "saved bridge $BRIDGE in the panel settings"
}

enroll_agent() {
  [ "$ROLE" = agent ] || return 0
  if [ -f "$HOST_DIR/keys/agent.pem" ]; then
    log "this host is already enrolled"
    return
  fi
  [ -n "$PANEL_URL" ] || ask PANEL_URL "panel agent address, like https://panel.ts.net:8041"
  [ -n "$ENROLL_TOKEN" ] || ask_secret ENROLL_TOKEN "enrollment token from the panel"
  [ -n "$PANEL_URL" ] && [ -n "$ENROLL_TOKEN" ] || die "an agent needs --panel and --enroll-token"
  run_as_hotdish "$BIN_PATH" agent enroll "$ENROLL_TOKEN" --panel "$PANEL_URL"
  if [ -f "$ETC_DIR/config.yml" ] && ! grep -q '^panel_url:' "$ETC_DIR/config.yml"; then
    printf 'panel_url: %s\n' "$PANEL_URL" >>"$ETC_DIR/config.yml"
  fi
}

install_service() {
  [ -f "$DEPLOY_DIR/hotdish.service" ] || die "no hotdish.service in the deploy files"
  if install_file 0644 root:root "$DEPLOY_DIR/hotdish.service" "$UNIT_PATH"; then
    UNIT_CHANGED=1
    systemctl daemon-reload
    log "installed the systemd unit"
  fi
  systemctl enable hotdish.service >/dev/null 2>&1
  if systemctl is-active --quiet hotdish.service; then
    if [ "$BINARY_CHANGED" -eq 1 ] || [ "$UNIT_CHANGED" -eq 1 ]; then
      systemctl restart hotdish.service
      log "restarted hotdish"
    else
      log "hotdish is already running"
    fi
  else
    systemctl start hotdish.service
    log "started hotdish"
  fi
}

check_health() {
  local url host
  if [ "$ROLE" = agent ]; then
    for _ in $(seq 1 30); do
      if ! systemctl is-active --quiet hotdish.service; then
        sleep 2
        continue
      fi
      if journalctl -u hotdish.service --since "-2min" --no-pager 2>/dev/null | grep -q 'is up, dialing'; then
        log "the agent is running and dialing the panel. check that this host shows as online on the panel's hosts page"
        return
      fi
      sleep 2
    done
    journalctl -u hotdish.service -n 20 --no-pager >&2 || true
    die "the agent didn't come up, the log is above"
  fi
  host=$LISTEN
  [ "$host" != "0.0.0.0" ] || host=127.0.0.1
  url="http://$host:$PORT/healthz"
  for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null "$url" 2>/dev/null; then
      log "the panel answers at $url"
      return
    fi
    sleep 2
  done
  journalctl -u hotdish.service -n 20 --no-pager >&2 || true
  die "the panel didn't answer at $url, the log is above"
}

write_if_changed() {
  local target=$1 content=$2
  if [ -f "$target" ] && [ "$(cat "$target")" = "$content" ]; then
    return 1
  fi
  mkdir -p "$(dirname "$target")"
  printf '%s\n' "$content" >"$target"
  return 0
}

harden_sysctl_and_logs() {
  modprobe br_netfilter 2>/dev/null || warn "couldn't load br_netfilter, the bridge sysctls will apply once it loads"
  write_if_changed /etc/modules-load.d/hotdish.conf "br_netfilter" || true
  local sysctl_content='net.ipv4.ip_forward = 0
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
net.bridge.bridge-nf-call-arptables = 0'
  if write_if_changed /etc/sysctl.d/90-hotdish.conf "$sysctl_content"; then
    log "wrote /etc/sysctl.d/90-hotdish.conf"
  fi
  sysctl -q -p /etc/sysctl.d/90-hotdish.conf >/dev/null || warn "some sysctl values didn't apply"

  local journal_content='[Journal]
Storage=persistent
SystemMaxUse=2G'
  mkdir -p /var/log/journal
  if write_if_changed /etc/systemd/journald.conf.d/90-hotdish.conf "$journal_content"; then
    systemctl restart systemd-journald
    log "journald is persistent and capped at 2G"
  fi
}

ssh_has_keys() {
  local home user=${SUDO_USER:-root}
  home=$(getent passwd "$user" | cut -d: -f6)
  [ -s "$home/.ssh/authorized_keys" ] || [ -s /root/.ssh/authorized_keys ]
}

nft_rules() {
  cat <<'NFT'
table inet hotdish
delete table inet hotdish
table inet hotdish {
  chain input {
    type filter hook input priority 0; policy drop;
    iif "lo" accept
    ct state established,related accept
    ct state invalid drop
    iifname "tailscale0" accept
    udp dport 41641 accept
    icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } accept
    icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, echo-request, nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
    udp sport 67 udp dport 68 accept
    udp sport 547 udp dport 546 accept
  }
}
NFT
}

confirm_out_of_band() {
  if [ "$CONFIRM_OOB" -eq 1 ]; then
    return 0
  fi
  have_tty || return 1
  log "the ssh lockdown and firewall can lock you out of this machine if something goes wrong"
  log "you need ipmi, your provider's rescue console or physical access to get back in if that happens"
  local confirmation=""
  ask confirmation "type yes if you have out of band access to this machine (ipmi, rescue console or physical)" ""
  [ "$confirmation" = "yes" ]
}

harden_ssh_and_firewall() {
  local tsip user=${SUDO_USER:-root}
  tsip=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
  if [ -z "$tsip" ]; then
    warn "tailscale has no ipv4 address, skipping the ssh lockdown and firewall"
    return 1
  fi
  ssh_has_keys || { warn "no authorized_keys for $user or root, skipping the ssh lockdown so you can't lock yourself out"; return 1; }
  install -d -m 0700 /var/lib/hotdish/rollback
  local backup=/var/lib/hotdish/rollback/nft.before rollback=/var/lib/hotdish/rollback/rollback.sh
  local dropin=/etc/ssh/sshd_config.d/10-hotdish.conf socket_dropin=/etc/systemd/system/ssh.socket.d/hotdish.conf
  local nft_file="$ETC_DIR/hotdish.nft"

  if nft list table inet hotdish >/dev/null 2>&1; then
    { printf 'delete table inet hotdish\n'; nft list table inet hotdish; } >"$backup"
  else
    printf 'table inet hotdish\ndelete table inet hotdish\n' >"$backup"
  fi
  cat >"$rollback" <<ROLLBACK
#!/usr/bin/env bash
sleep 120
if [ ! -e $CONFIRM_FILE ]; then
  nft -f $backup
  rm -f $dropin $socket_dropin
  systemctl daemon-reload
  systemctl restart ssh.socket 2>/dev/null || true
  systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service 2>/dev/null || true
fi
ROLLBACK
  chmod 0700 "$rollback"
  rm -f "$CONFIRM_FILE"

  nft_rules >"$nft_file"
  chmod 0644 "$nft_file"
  nft -c -f "$nft_file" || die "nft rejected the firewall rules"

  local ssh_changed=0 content
  content="PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
ListenAddress $tsip"
  write_if_changed "$dropin" "$content" && ssh_changed=1
  if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
    content="[Socket]
ListenStream=
ListenStream=$tsip:22
FreeBind=yes"
    write_if_changed "$socket_dropin" "$content" && ssh_changed=1
  fi
  if ! sshd -t; then
    rm -f "$dropin" "$socket_dropin"
    die "sshd rejected the new configuration, removed it"
  fi

  log "applying the firewall and ssh lockdown, they roll back in 2 minutes unless you confirm"
  setsid nohup "$rollback" >/dev/null 2>&1 &
  local rollback_pid=$!
  nft -f "$nft_file"
  if [ "$ssh_changed" -eq 1 ]; then
    systemctl daemon-reload
    systemctl restart ssh.socket 2>/dev/null || true
    systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service 2>/dev/null || true
  fi
  log "from a NEW ssh connection over tailscale run: ssh $user@$tsip sudo touch $CONFIRM_FILE"
  log "waiting up to 2 minutes for that"
  local waited=0
  while [ "$waited" -lt 120 ]; do
    if [ -e "$CONFIRM_FILE" ]; then
      kill "$rollback_pid" 2>/dev/null || true
      pkill -f "$rollback" 2>/dev/null || true
      rm -f "$CONFIRM_FILE"
      persist_firewall
      log "confirmed, the lockdown stays"
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  sleep 5
  warn "no confirmation, the firewall and ssh changes are being rolled back"
  return 1
}

persist_firewall() {
  if ! grep -qF 'include "/etc/hotdish/hotdish.nft"' /etc/nftables.conf 2>/dev/null; then
    printf '\ninclude "/etc/hotdish/hotdish.nft"\n' >>/etc/nftables.conf
  fi
  systemctl enable nftables.service >/dev/null 2>&1 || true
  log "the firewall will load at boot"
}

harden() {
  if [ "$HARDEN" -eq 0 ]; then
    log "skipping hardening, run this again without --no-harden when you're ready"
    return
  fi
  if ! tailscale_running; then
    warn "tailscale isn't running, skipping hardening because the lockdown only lets tailscale in"
    return
  fi
  if ! systemctl is-active --quiet hotdish.service; then
    warn "hotdish isn't running, skipping hardening until it is"
    return
  fi
  harden_sysctl_and_logs
  if ! confirm_out_of_band; then
    warn "no out of band access confirmed, so the ssh lockdown and firewall are skipped. rerun with --confirm-oob once you have ipmi or a rescue console"
    return
  fi
  harden_ssh_and_firewall || warn "the ssh lockdown and firewall aren't in place"
}

finish() {
  log "done, hotdish is installed and running"
  if [ "$ROLE" != agent ]; then
    log "the panel listens on $LISTEN:$PORT. reach it with tailscale serve or an ssh tunnel"
  fi
  log "hotdish doctor will tell you if anything on this host looks off"
}

main() {
  parse_args "$@"
  trap cleanup EXIT
  preflight
  install_packages
  fetch_release
  create_user_and_dirs
  if runs_host; then
    install_helper
    configure_libvirt_and_patching
    choose_bridge
  fi
  install_binary
  fetch_cloud_image
  join_tailscale
  import_state
  create_admin
  store_bridge
  enroll_agent
  install_service
  check_health
  harden
  finish
}

main "$@"
