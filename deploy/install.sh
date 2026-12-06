#!/usr/bin/env bash
set -euo pipefail

REPO="joshmn/hotdish"
API="https://api.github.com"
MINISIGN_PUBLIC_KEY="RWTcycSBSQfEuQfaO+zURERiFbIzZfkRFmvRPOLHFiIvq49GT98+9oHi"

BIN_PATH=/usr/local/bin/hotdish
LIB_DIR=/usr/local/lib/hotdish
HELPER_PATH="$LIB_DIR/hotdish-helper"
ETC_DIR=/etc/hotdish
STATE_DIR=/var/lib/hotdish
CONTROLLER_DIR="$STATE_DIR/controller"
HOST_DIR="$STATE_DIR/host"
UNIT_PATH=/etc/systemd/system/hotdish.service
VM_FIREWALL_SYSCTL=/etc/sysctl.d/91-hotdish-vm-firewall.conf
SUDOERS_PATH=/etc/sudoers.d/hotdish
CONFIRM_FILE=/run/hotdish-confirm
LOCKDOWN_LOCK=/run/hotdish-lockdown.lock
LOCKDOWN_DECISION=/run/hotdish-lockdown.decision
TRIAL_DIR=/run/hotdish-trial
ROLLBACK_DIR=/var/lib/hotdish/rollback
TRIAL_SECONDS=140
ROLLBACK_SECONDS=150
AGENT_PORT=8041
IMAGE_BASE="https://cloud-images.ubuntu.com/noble/current"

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
ENROLL_TOKEN="${HOTDISH_ENROLL_TOKEN:-}"
TS_AUTH_KEY="${TS_AUTHKEY:-}"
LISTEN="127.0.0.1"
PORT=8040
USE_TAILSCALE=1
TAILSCALE_SSH=1
AUTO_UPDATES=1
TIME_SYNC=1
GUESTS_SHUTDOWN=1
ZFS_TARGET=""
ZFS_ARC_CONF=/etc/modprobe.d/hotdish-zfs.conf
if [ "${HOTDISH_NO_TAILSCALE:-0}" = 1 ]; then
  USE_TAILSCALE=0
fi
if [ "${HOTDISH_NO_TAILSCALE_SSH:-0}" = 1 ]; then
  TAILSCALE_SSH=0
fi

WORK_DIR=""
ARCH=""
BINARY_CHANGED=0
UNIT_CHANGED=0
REINSTALL=0

log() {
  printf 'hotdish: %s\n' "$*"
}

refuse_symlink() {
  if [ -L "$1" ]; then
    die "$1 is a symlink and hotdish won't write through it. swap in the real file or folder and run this again"
  fi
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

  --role all|panel|agent        what this machine does, default all. controller also works for panel
  --bridge name                 host bridge the vms attach to
  --version vX.Y.Z              install a specific release instead of the latest
  --no-harden                   skip ssh lockdown, firewall, sysctl and journald changes
                                agents get the ssh lockdown and firewall from the panel once they connect
  --confirm-oob                 you have ipmi or a rescue console, so skip the question
  --no-tailscale                don't install or join tailscale, the agent dials the --panel address as given
                                same as HOTDISH_NO_TAILSCALE=1
  --no-tailscale-ssh            don't turn on tailscale ssh, same as HOTDISH_NO_TAILSCALE_SSH=1
  --no-auto-updates             don't turn on automatic security updates
  --no-time-sync                don't install or turn on chrony
  --no-libvirt-guests           don't change how vms shut down when the host reboots
  --zfs pool|dataset            put vm storage on this zfs pool (as pool/hotdish) or dataset
                                without it, a host with one zfs pool uses that pool (it asks first at a terminal)
  --no-zfs                      leave vm storage where it is, even if the host has a zfs pool
  --import file                 panel: restore a hotdish export
  --import-from-s3              panel: restore the latest nightly database backup
  --recovery-kit file           recovery kit for --import-from-s3
  --panel url                   agent: the panel's agent address, like https://panel.ts.net:8041
  --listen address              panel listen address, default 127.0.0.1
  --port number                 panel port, default 8040
  --allow-no-kvm                go on without /dev/kvm, vms run emulated and slow
  --binary file                 use a local binary instead of downloading one
  --deploy-dir dir              use a local deploy directory instead of the release bundle
  -h, --help                    this text

secrets never go on the command line. set them in the environment, or wait for the prompt:
  GITHUB_TOKEN                  github token with read access to the private repo
  TS_AUTHKEY                    tailscale auth key, or leave it out and log in with a browser link
  HOTDISH_ENROLL_TOKEN          agent: the one-time token from the panel
TEXT
}

have_tty() {
  [ "${HOTDISH_NONINTERACTIVE:-0}" = 1 ] && return 1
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
      --no-tailscale) USE_TAILSCALE=0; shift ;;
      --no-tailscale-ssh) TAILSCALE_SSH=0; shift ;;
      --no-auto-updates) AUTO_UPDATES=0; shift ;;
      --no-time-sync) TIME_SYNC=0; shift ;;
      --no-libvirt-guests) GUESTS_SHUTDOWN=0; shift ;;
      --zfs) ZFS_TARGET=${2:-}; [ -n "$ZFS_TARGET" ] || die "--zfs needs a pool or dataset name"; shift 2 ;;
      --no-zfs) ZFS_TARGET=none; shift ;;
      --import) IMPORT_FILE=${2:-}; shift 2 ;;
      --import-from-s3) IMPORT_S3=1; shift ;;
      --recovery-kit) RECOVERY_KIT=${2:-}; shift 2 ;;
      --bridge) BRIDGE=${2:-}; shift 2 ;;
      --github-token | --enroll-token | --tailscale-auth-key) die "$1 is gone because secrets on the command line end up in ps and shell history. set GITHUB_TOKEN, HOTDISH_ENROLL_TOKEN or TS_AUTHKEY in the environment, or wait for the prompt" ;;
      --version) VERSION=${2:-}; shift 2 ;;
      --binary) BINARY_OVERRIDE=${2:-}; shift 2 ;;
      --deploy-dir) DEPLOY_DIR_OVERRIDE=${2:-}; shift 2 ;;
      --allow-no-kvm) ALLOW_NO_KVM=1; shift ;;
      --confirm-oob) CONFIRM_OOB=1; shift ;;
      --panel) PANEL_URL=${2:-}; shift 2 ;;
      --listen) LISTEN=${2:-}; shift 2 ;;
      --port) PORT=${2:-}; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; die "unknown option $1" ;;
    esac
  done
  [ "$ROLE" = panel ] && ROLE=controller
  case "$ROLE" in
    all | controller | agent) ;;
    *) die "role has to be all, panel or agent" ;;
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
  if [ -n "$ZFS_TARGET" ] && [ "$ZFS_TARGET" != none ]; then
    [ "$ROLE" != controller ] || die "--zfs is for hosts that run vms, and a panel-only install doesn't"
    [[ "$ZFS_TARGET" =~ ^[A-Za-z0-9][A-Za-z0-9_.:/-]*$ ]] && [[ "$ZFS_TARGET" != */ ]] || die "$ZFS_TARGET doesn't look like a zfs pool or dataset name"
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
  [ "${ID:-}" = ubuntu ] || die "hotdish needs ubuntu 24.04 or newer, this is ${ID:-something unknown}"
  dpkg --compare-versions "${VERSION_ID:-0}" ge 24.04 || die "hotdish needs ubuntu 24.04 or newer, this is ${VERSION_ID:-an unknown version}"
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
  local -a wanted=(ca-certificates curl jq openssh-client openssh-server tar zstd age minisign acl nftables util-linux gpgv)
  local -a missing=()
  local package
  if runs_host; then
    wanted+=(libvirt-daemon-system libvirt-clients virtinst qemu-utils cloud-image-utils xorriso libguestfs-tools smartmontools iptables ebtables dnsmasq-base apparmor ubuntu-cloudimage-keyring swtpm swtpm-tools)
    if [ "$AUTO_UPDATES" -eq 1 ]; then
      wanted+=(unattended-upgrades)
    fi
    if [ "$TIME_SYNC" -eq 1 ]; then
      wanted+=(chrony)
    fi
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
  if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
    log "ubuntu is busy installing updates in the background, waiting up to 15 minutes for it to finish"
  fi
  apt-get -o DPkg::Lock::Timeout=900 update -qq
  apt-get -o DPkg::Lock::Timeout=900 install -y -qq "${missing[@]}"
}

gh_curl() {
  printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" | curl -fsSL -K - -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

gh_get() {
  gh_curl -H "Accept: application/vnd.github+json" "$API$1"
}

gh_download() {
  gh_curl -H "Accept: application/octet-stream" -o "$2" "$API/repos/$REPO/releases/assets/$1"
}

resolve_token() {
  if [ -z "$GITHUB_TOKEN" ] && [ -s "$ETC_DIR/github-token" ]; then
    GITHUB_TOKEN=$(tr -d '[:space:]' <"$ETC_DIR/github-token")
  fi
  if [ -z "$GITHUB_TOKEN" ]; then
    ask_secret GITHUB_TOKEN "github token with read access to $REPO (typing is hidden)"
  fi
  [ -n "$GITHUB_TOKEN" ] || die "no github token, and the release is private. make one with read access to $REPO, then run: GITHUB_TOKEN=yourtoken sudo -E ./install.sh"
  [[ "$GITHUB_TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]] || die "that doesn't look like a github token, it has characters a token never does"
}

save_token() {
  [ -n "$GITHUB_TOKEN" ] || return 0
  refuse_symlink "$ETC_DIR/github-token"
  if [ ! -f "$ETC_DIR/github-token" ] || [ "$(cat "$ETC_DIR/github-token")" != "$GITHUB_TOKEN" ]; then
    (umask 077 && printf '%s\n' "$GITHUB_TOKEN" >"$ETC_DIR/github-token")
    log "saved the github token to $ETC_DIR/github-token so upgrades can reuse it"
  fi
  chmod 0600 "$ETC_DIR/github-token"
  chown -h root:root "$ETC_DIR/github-token"
}

verify_signature() {
  local file=$1 signature=$2 expected=$3 output comment
  output=$(minisign -V -m "$file" -x "$signature" -P "$MINISIGN_PUBLIC_KEY" 2>&1) || die "the signature on $(basename "$file") didn't verify, nothing was installed"
  comment=$(printf '%s\n' "$output" | sed -n 's/^Trusted comment: //p' | head -n 1)
  [ "$comment" = "$expected" ] || die "the signature on $(basename "$file") is for a different release or file ($comment), nothing was installed"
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
  WORK_DIR=$(mktemp -d /var/tmp/hotdish-install.XXXXXX)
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
      fetch_asset "$release" "$asset" "$NEW_BINARY" "$sums" "hotdish ${tag#v} $ARCH"
    fi
  fi
  if [ -z "$DEPLOY_DIR_OVERRIDE" ]; then
    fetch_asset "$release" "hotdish-deploy.tar.gz" "$WORK_DIR/hotdish-deploy.tar.gz" "$sums" "hotdish ${tag#v} deploy"
    if tar -tvzf "$WORK_DIR/hotdish-deploy.tar.gz" | grep -qv '^-'; then
      die "the deploy bundle has more than plain files in it, nothing was installed"
    fi
    tar -xzf "$WORK_DIR/hotdish-deploy.tar.gz" -C "$DEPLOY_DIR" --no-same-owner --no-same-permissions
  fi
}

fetch_asset() {
  local release=$1 name=$2 target=$3 sums=$4 expected_comment=$5 id signature_id
  id=$(printf '%s' "$release" | jq -r --arg name "$name" '.assets[] | select(.name == $name) | .id')
  signature_id=$(printf '%s' "$release" | jq -r --arg name "$name.minisig" '.assets[] | select(.name == $name) | .id')
  [ -n "$id" ] || die "the release has no $name asset"
  [ -n "$signature_id" ] || die "the release has no $name.minisig asset"
  log "downloading $name"
  gh_download "$id" "$target"
  gh_download "$signature_id" "$target.minisig"
  verify_checksum "$target" "$name" "$sums"
  verify_signature "$target" "$target.minisig" "$expected_comment"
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
  refuse_symlink "$path"
  install -d -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$path"
}

zfs_dataset_at() {
  { zfs list -H -t filesystem -o name,mountpoint 2>/dev/null || true; } | awk -F'\t' -v dir="$1" '$2 == dir { print $1; exit }'
}

zfs_pools() {
  zpool list -H -o name 2>/dev/null | grep -vx -e bpool -e '' || true
}

dir_has_files() {
  [ -d "$1" ] && [ -n "$(find "$1" -mindepth 1 -print -quit 2>/dev/null)" ]
}

limit_zfs_arc() {
  if [ -f "$ZFS_ARC_CONF" ]; then
    log "leaving the zfs cache limit in $ZFS_ARC_CONF alone"
    return 0
  fi
  if grep -Eqs '^[[:space:]]*options[[:space:]]+zfs[[:space:]].*zfs_arc_max=' /etc/modprobe.d/*.conf; then
    log "zfs_arc_max is already set in /etc/modprobe.d, leaving the zfs cache size alone"
    return 0
  fi
  local total_kb bytes
  total_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
  bytes=$((total_kb * 1024 / 10))
  [ "$bytes" -le $((16 * 1024 * 1024 * 1024)) ] || bytes=$((16 * 1024 * 1024 * 1024))
  [ "$bytes" -ge $((1024 * 1024 * 1024)) ] || bytes=$((1024 * 1024 * 1024))
  write_if_changed "$ZFS_ARC_CONF" "options zfs zfs_arc_max=$bytes" || true
  if [ -w /sys/module/zfs/parameters/zfs_arc_max ]; then
    printf '%s\n' "$bytes" >/sys/module/zfs/parameters/zfs_arc_max || warn "couldn't lower the zfs cache limit on the running system, it takes effect after a reboot"
  fi
  if [ "$(findmnt -no FSTYPE / 2>/dev/null || true)" = zfs ]; then
    update-initramfs -u -k all >/dev/null 2>&1 || warn "update-initramfs failed. run it yourself, or the zfs cache limit won't survive a reboot"
  fi
  log "capped the zfs cache at $((bytes / 1024 / 1024)) mb to leave the memory for vms. it's set in $ZFS_ARC_CONF if you want a different number"
}

setup_zfs() {
  [ "$ZFS_TARGET" != none ] || return 0
  if ! command -v zfs >/dev/null 2>&1 || ! command -v zpool >/dev/null 2>&1; then
    [ -z "$ZFS_TARGET" ] || die "--zfs needs zfs installed. install zfsutils-linux and create a pool first"
    return 0
  fi
  local existing
  existing=$(zfs_dataset_at "$HOST_DIR")
  if [ -n "$existing" ]; then
    log "vm storage is on the zfs dataset $existing"
    limit_zfs_arc
    return 0
  fi
  local -a pools=()
  mapfile -t pools < <(zfs_pools)
  local dataset="" pool="" reply=""
  if [ -n "$ZFS_TARGET" ]; then
    pool=${ZFS_TARGET%%/*}
    printf '%s\n' "${pools[@]}" | grep -qx -- "$pool" || die "there's no zfs pool called $pool, found: ${pools[*]:-none}"
    dataset=$ZFS_TARGET
    [ "$dataset" != "$pool" ] || dataset="$pool/hotdish"
  else
    [ "${#pools[@]}" -gt 0 ] || return 0
    if dir_has_files "$HOST_DIR"; then
      log "$HOST_DIR already has files in it, so vm storage stays put. the docs cover moving it onto zfs"
      return 0
    fi
    if [ "${#pools[@]}" -gt 1 ]; then
      if ! have_tty; then
        warn "found zfs pools ${pools[*]}, vm storage stays on $(findmnt -no TARGET --target "$STATE_DIR" 2>/dev/null || echo /). pass --zfs name to pick one"
        return 0
      fi
      ask reply "found zfs pools ${pools[*]}. which one should hold vm storage, or none" none
      [ "$reply" != none ] || return 0
      printf '%s\n' "${pools[@]}" | grep -qx -- "$reply" || die "there's no zfs pool called $reply"
      pool=$reply
    else
      pool=${pools[0]}
      ask reply "found the zfs pool $pool, put vm storage on it as $pool/hotdish (y/n)" y
      case "$reply" in
        y | Y | yes) ;;
        *) log "leaving vm storage off zfs"; return 0 ;;
      esac
    fi
    dataset="$pool/hotdish"
  fi
  if dir_has_files "$HOST_DIR"; then
    die "$HOST_DIR already has files in it and mounting zfs there would hide them. the docs cover moving it onto zfs"
  fi
  if zfs list -H -o name "$dataset" >/dev/null 2>&1; then
    local current
    current=$(zfs get -H -o value mountpoint "$dataset")
    die "the zfs dataset $dataset already exists (mounted at $current). point it at $HOST_DIR yourself or pick another with --zfs"
  fi
  log "creating the zfs dataset $dataset for vm storage"
  zfs create -p -o mountpoint="$HOST_DIR" -o compression=lz4 -o recordsize=64K -o atime=off -o xattr=sa -o hotdish:managed=yes "$dataset" ||
    die "couldn't create the zfs dataset $dataset, the error is above"
  log "vm storage is on $dataset, with lz4 compression and a 64K record size to suit qcow2"
  limit_zfs_arc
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
    refuse_symlink "$ETC_DIR/secret.key"
    chown -h hotdish:hotdish "$ETC_DIR/secret.key"
    chmod 0600 "$ETC_DIR/secret.key"
  fi
  if runs_host; then
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/disks"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/images"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/seeds"
    ensure_dir 0711 hotdish:hotdish "$HOST_DIR/scratch"
    ensure_dir 0750 root:hotdish "$HOST_DIR/console"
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

keep_tailscale_ssh_choice() {
  [ "$TAILSCALE_SSH" -eq 0 ] || return 0
  local state="$STATE_DIR/converge-done"
  refuse_symlink "$state"
  if ! grep -qxF 001-tailscale-ssh "$state" 2>/dev/null; then
    printf '001-tailscale-ssh\n' >>"$state"
    chmod 0644 "$state"
    log "later agent updates will leave tailscale ssh off too"
  fi
}

write_config() {
  refuse_symlink "$ETC_DIR/config.yml"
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
    chown -h root:hotdish "$ETC_DIR/config.yml"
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
  local mode=$1 owner=$2 source=$3 target=$4 staged
  refuse_symlink "$target"
  if [ -f "$target" ] && cmp -s "$source" "$target"; then
    chmod "$mode" "$target"
    chown -h "$owner" "$target"
    return 1
  fi
  staged="$(dirname "$target")/.$(basename "$target").new"
  rm -f -- "$staged"
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" -T "$source" "$staged"
  sync "$staged"
  mv -T -- "$staged" "$target"
  return 0
}

install_helper() {
  [ -f "$DEPLOY_DIR/hotdish-helper" ] || die "no hotdish-helper in the deploy files"
  [ -f "$DEPLOY_DIR/sudoers" ] || die "no sudoers file in the deploy files"
  ensure_dir 0755 root:root "$LIB_DIR"
  refuse_symlink "$LIB_DIR"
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

make_kernels_readable() {
  local kernel current hook=/etc/kernel/postinst.d/zz-hotdish-vmlinuz
  for kernel in /boot/vmlinuz-*; do
    if [ ! -f "$kernel" ] || [ -L "$kernel" ]; then
      continue
    fi
    current=$(dpkg-statoverride --list "$kernel" 2>/dev/null || true)
    if [ "$current" != "root root 644 $kernel" ] && [ "$current" != "root root 0644 $kernel" ]; then
      if [ -n "$current" ]; then
        dpkg-statoverride --remove "$kernel"
      fi
      dpkg-statoverride --update --add root root 0644 "$kernel"
      log "made $kernel readable so the guest disk tools can run"
    fi
  done
  mkdir -p /etc/kernel/postinst.d
  refuse_symlink "$hook"
  cat >"$WORK_DIR/zz-hotdish-vmlinuz" <<'HOOK'
#!/bin/sh
set -e
image="${2:-/boot/vmlinuz-$1}"
case "$image" in
  /boot/vmlinuz-*) ;;
  *) exit 0 ;;
esac
[ -f "$image" ] || exit 0
current=$(dpkg-statoverride --list "$image" 2>/dev/null || true)
if [ -z "$current" ]; then
  dpkg-statoverride --update --add root root 0644 "$image"
fi
chmod 0644 "$image"
HOOK
  if install_file 0755 root:root "$WORK_DIR/zz-hotdish-vmlinuz" "$hook"; then
    log "installed $hook so new kernels stay readable"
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
  if [ "$GUESTS_SHUTDOWN" -eq 0 ]; then
    log "leaving how vms shut down on reboot alone, like you asked"
    systemctl enable --now libvirtd.service >/dev/null 2>&1 || systemctl enable --now libvirtd.socket >/dev/null 2>&1 || true
    configure_patching
    return
  fi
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
  configure_patching
}

configure_patching() {
  if [ "$AUTO_UPDATES" -eq 1 ]; then
    configure_auto_updates
  else
    log "leaving automatic security updates alone, like you asked"
  fi
  if [ "$TIME_SYNC" -eq 1 ]; then
    systemctl enable --now chrony.service >/dev/null 2>&1 || true
  else
    log "leaving clock sync alone, like you asked"
  fi
}

configure_auto_updates() {
  local auto=/etc/apt/apt.conf.d/20auto-upgrades
  local auto_content='APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";'
  if [ ! -f "$auto" ] || [ "$(cat "$auto")" != "$auto_content" ]; then
    printf '%s\n' "$auto_content" >"$auto"
    log "turned on unattended security upgrades"
  fi
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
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
  refuse_symlink "$BIN_PATH"
  install -m 0755 -o root -g root -T "$NEW_BINARY" "$BIN_PATH.new"
  sync "$BIN_PATH.new"
  mv -T -- "$BIN_PATH.new" "$BIN_PATH"
  BINARY_CHANGED=1
  log "installed $BIN_PATH $("$BIN_PATH" version 2>/dev/null || true)"
}

fetch_cloud_image() {
  runs_host || return 0
  local name="noble-server-cloudimg-$ARCH.img"
  local target="$HOST_DIR/images/$name"
  refuse_symlink "$HOST_DIR/images"
  local sums="$WORK_DIR/image-SHA256SUMS" expected actual
  curl -fsSL -o "$sums" "$IMAGE_BASE/SHA256SUMS" || die "couldn't download the ubuntu image checksums"
  curl -fsSL -o "$sums.gpg" "$IMAGE_BASE/SHA256SUMS.gpg" || die "couldn't download the signature for the ubuntu image checksums"
  gpgv --keyring /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg "$sums.gpg" "$sums" >/dev/null 2>&1 || die "the ubuntu image checksums failed their signature check, so they aren't trusted. run this again, and if it keeps happening look at your network"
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
  local staged="$WORK_DIR/$name"
  curl -fSL --progress-bar -o "$staged" "$IMAGE_BASE/$name"
  actual=$(sha256sum "$staged" | awk '{print $1}')
  [ "$actual" = "$expected" ] || die "$name doesn't match its checksum, so the download is corrupt. run this again"
  refuse_symlink "$target"
  install -m 0644 -o hotdish -g hotdish -T "$staged" "$target"
  rm -f "$staged"
  log "the ubuntu image is downloaded and checks out"
}

tailscale_running() {
  command -v tailscale >/dev/null 2>&1 && [ "$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty')" = "Running" ]
}

enable_tailscale_ssh() {
  if [ "$TAILSCALE_SSH" -eq 0 ]; then
    log "left tailscale ssh off, like you asked"
    return
  fi
  if tailscale set --ssh --accept-risk=lose-ssh >/dev/null 2>&1 || tailscale set --ssh >/dev/null 2>&1; then
    log "turned on tailscale ssh, so you can ssh root@$(tailscale ip -4 2>/dev/null | head -n 1) from your tailnet without a password"
  else
    log "couldn't turn on tailscale ssh, regular ssh still works"
  fi
}

join_tailscale() {
  if [ "$USE_TAILSCALE" -eq 0 ]; then
    log "skipping tailscale, like you asked"
    return
  fi
  if tailscale_running; then
    log "tailscale is up, ip $(tailscale ip -4 2>/dev/null | head -n 1)"
    enable_tailscale_ssh
    return
  fi
  if ! command -v tailscale >/dev/null 2>&1; then
    log "installing tailscale"
    curl -fsSL -o "$WORK_DIR/tailscale-install.sh" https://tailscale.com/install.sh
    sh "$WORK_DIR/tailscale-install.sh"
  fi
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
  if [ -z "$TS_AUTH_KEY" ]; then
    ask_secret TS_AUTH_KEY "tailscale auth key, or press enter to log in with a browser link instead"
  fi
  if [ -n "$TS_AUTH_KEY" ]; then
    local key_file="$WORK_DIR/tailscale.key"
    (umask 077 && printf '%s' "$TS_AUTH_KEY" >"$key_file")
    tailscale up --auth-key="file:$key_file"
    rm -f "$key_file"
  else
    have_tty || die "no tailscale auth key, and no terminal to show a login link on. set TS_AUTHKEY in the environment and run this again"
    tailscale up
  fi
  tailscale_running || die "tailscale didn't come up"
  log "joined tailscale, ip $(tailscale ip -4 2>/dev/null | head -n 1)"
  enable_tailscale_ssh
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
  local passphrase="" source staged
  ask_secret passphrase "passphrase for the export or recovery kit (typing is hidden)"
  [ -n "$passphrase" ] || die "the import needs the passphrase you chose when you made the export or recovery kit"
  if [ -n "$IMPORT_FILE" ]; then
    source=$IMPORT_FILE
  else
    source=$RECOVERY_KIT
  fi
  staged=$(runuser -u hotdish -- mktemp "$CONTROLLER_DIR/import.XXXXXX")
  runuser -u hotdish -- tee "$staged" <"$source" >/dev/null || { runuser -u hotdish -- rm -f "$staged"; die "couldn't copy $source into place"; }
  if [ -n "$IMPORT_FILE" ]; then
    printf '%s\n' "$passphrase" | run_as_hotdish "$BIN_PATH" import "$staged" --passphrase-stdin || { runuser -u hotdish -- rm -f "$staged"; die "the import failed, check the passphrase and the file, then run this again"; }
  else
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
    printf '%s\n' "$passphrase" | runuser -u hotdish -w HOTDISH_S3_ENDPOINT,HOTDISH_S3_REGION,HOTDISH_S3_BUCKET,HOTDISH_S3_PREFIX,HOTDISH_S3_ACCESS_KEY,HOTDISH_S3_SECRET_KEY,HOTDISH_S3_PATH_STYLE -- "$BIN_PATH" import --from-s3 --recovery-kit "$staged" --passphrase-stdin || { runuser -u hotdish -- rm -f "$staged"; die "the import failed, check the passphrase, the recovery kit and the S3 details, then run this again"; }
  fi
  runuser -u hotdish -- rm -f "$staged"
  log "imported the panel state"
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
  [ -n "$PANEL_URL" ] || ask PANEL_URL "panel agent address, shown on the panel's hosts page, like https://panel.ts.net:8041"
  [ -n "$ENROLL_TOKEN" ] || ask_secret ENROLL_TOKEN "enrollment token from the panel's hosts page (typing is hidden)"
  if [ -z "$PANEL_URL" ] || [ -z "$ENROLL_TOKEN" ]; then
    die "an agent needs the panel's agent address and an enrollment token, both from the panel's hosts page. pass --panel url and set HOTDISH_ENROLL_TOKEN, or run this at a terminal and it'll ask"
  fi
  printf '%s\n' "$ENROLL_TOKEN" | run_as_hotdish "$BIN_PATH" agent enroll --token-stdin --panel "$PANEL_URL"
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

forward_drops() {
  if command -v docker >/dev/null 2>&1 || [ -S /var/run/docker.sock ]; then
    echo "docker is installed and it drops forwarded traffic"
    return 0
  fi
  if command -v iptables >/dev/null 2>&1 && iptables -S FORWARD 2>/dev/null | grep -qx -- '-P FORWARD DROP'; then
    echo "the host firewall drops forwarded traffic (ufw or similar)"
    return 0
  fi
  if command -v nft >/dev/null 2>&1 && nft list ruleset 2>/dev/null | grep -Eq 'hook forward .*policy drop'; then
    echo "an nftables forward chain drops traffic"
    return 0
  fi
  return 1
}

forwarding_needed() {
  local prefs net
  prefs=$(tailscale debug prefs 2>/dev/null || true)
  if jq -e '(.AdvertiseRoutes // []) | length > 0' >/dev/null 2>&1 <<<"$prefs"; then
    echo "tailscale shares a network or runs an exit node through this machine"
    return 0
  fi
  if command -v docker >/dev/null 2>&1 || [ -S /var/run/docker.sock ]; then
    echo "docker containers on this machine need it"
    return 0
  fi
  if command -v virsh >/dev/null 2>&1; then
    while IFS= read -r net; do
      [ -n "$net" ] || continue
      if virsh -c qemu:///system net-dumpxml "$net" 2>/dev/null | grep -E '<forward[ />]' | grep -Evq "mode=['\"](bridge|hostdev|passthrough|private|vepa)['\"]"; then
        echo "the libvirt network $net shares this machine's connection"
        return 0
      fi
    done < <(virsh -c qemu:///system net-list --name 2>/dev/null || true)
  fi
  return 1
}

hotdish_sysctl() {
  local forward=$1 rp=$2 bridge_nf=$3
  printf '%s\n' \
    "net.ipv4.ip_forward = ${forward}" \
    "net.ipv4.conf.all.rp_filter = ${rp}" \
    "net.ipv4.conf.default.rp_filter = ${rp}" \
    "net.ipv4.conf.all.accept_redirects = 0" \
    "net.ipv4.conf.default.accept_redirects = 0" \
    "net.ipv4.conf.all.send_redirects = 0" \
    "net.ipv6.conf.all.accept_redirects = 0" \
    "net.ipv6.conf.default.accept_redirects = 0" \
    "kernel.kptr_restrict = 2" \
    "kernel.dmesg_restrict = 1" \
    "kernel.unprivileged_bpf_disabled = 1" \
    "net.bridge.bridge-nf-call-iptables = ${bridge_nf}"
  if ! grep -qx 'net.bridge.bridge-nf-call-ip6tables = 1' "$VM_FIREWALL_SYSCTL" 2>/dev/null; then
    printf '%s\n' "net.bridge.bridge-nf-call-ip6tables = 0"
  fi
  printf '%s\n' "net.bridge.bridge-nf-call-arptables = 0"
}

harden_sysctl_and_logs() {
  modprobe br_netfilter 2>/dev/null || warn "couldn't load br_netfilter, the bridge sysctls will apply once it loads"
  write_if_changed /etc/modules-load.d/hotdish.conf "br_netfilter" || true
  local bridge_nf=1 reason forward=0 rp=1 prefs
  if reason=$(forward_drops); then
    bridge_nf=0
    warn "vm firewalls stay off on this host because ${reason}. turning on bridge filtering would cut every vm off the network"
  fi
  if reason=$(forwarding_needed); then
    forward=1
    log "left packet forwarding on because ${reason}"
  fi
  prefs=$(tailscale debug prefs 2>/dev/null || true)
  if jq -e '((.AdvertiseRoutes // []) | length > 0) or ((.ExitNodeID // "") != "")' >/dev/null 2>&1 <<<"$prefs"; then
    rp=2
  fi
  local sysctl_content
  sysctl_content=$(hotdish_sysctl "$forward" "$rp" "$bridge_nf")
  if write_if_changed /etc/sysctl.d/90-hotdish.conf "$sysctl_content"; then
    log "wrote /etc/sysctl.d/90-hotdish.conf"
  fi
  sysctl -q -p /etc/sysctl.d/90-hotdish.conf >/dev/null || warn "some sysctl values didn't apply"
  if [ "$bridge_nf" = 1 ] && grep -qx 'net.bridge.bridge-nf-call-ip6tables = 1' "$VM_FIREWALL_SYSCTL" 2>/dev/null; then
    sysctl -q -w net.bridge.bridge-nf-call-ip6tables=1 >/dev/null || warn "couldn't turn on ipv6 bridge filtering, vm firewalls won't cover ipv6 until the next reboot"
  fi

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
NFT
  if [ "$ROLE" != agent ]; then
    printf '    tcp dport %s accept\n' "$AGENT_PORT"
  fi
  cat <<'NFT'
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

write_rollback_script() {
  local script=$1 dropin=$2 socket_etc=$3 socket_run=$4 backup=$5
  cat >"$script" <<ROLLBACK
#!/usr/bin/env bash
if [ "\${1:-}" != now ]; then
  sleep $ROLLBACK_SECONDS
fi
exec 9>$LOCKDOWN_LOCK
flock 9
if [ -s $LOCKDOWN_DECISION ]; then
  exit 0
fi
if [ -e $CONFIRM_FILE ]; then
  echo kept >$LOCKDOWN_DECISION
  exit 0
fi
echo rolled-back >$LOCKDOWN_DECISION
nft -f $backup/nft.before
if [ -e $backup/sshd.conf ]; then
  cp -p $backup/sshd.conf $dropin
else
  rm -f $dropin
fi
rm -f $socket_run
if [ -e $backup/socket.conf ]; then
  cp -p $backup/socket.conf $socket_etc
fi
systemctl daemon-reload
systemctl restart ssh.socket 2>/dev/null || true
systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service 2>/dev/null || true
ROLLBACK
  chmod 0700 "$script"
}

decide_to_keep() {
  local decision
  exec 8>"$LOCKDOWN_LOCK"
  flock 8
  decision=$(cat "$LOCKDOWN_DECISION" 2>/dev/null || true)
  if [ "$decision" = "rolled-back" ]; then
    exec 8>&-
    return 1
  fi
  echo kept >"$LOCKDOWN_DECISION"
  exec 8>&-
  return 0
}

harden_ssh_and_firewall() {
  local tsip user=${SUDO_USER:-root}
  tsip=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
  if [ -z "$tsip" ]; then
    warn "tailscale has no ipv4 address, skipping the ssh lockdown and firewall"
    return 1
  fi
  ssh_has_keys || { warn "no authorized_keys for $user or root, so the ssh lockdown is skipped (it would lock you out). add your public key to ~/.ssh/authorized_keys and run this again"; return 1; }

  local dropin=/etc/ssh/sshd_config.d/10-hotdish.conf
  local socket_etc=/etc/systemd/system/ssh.socket.d/hotdish.conf
  local socket_run=/run/systemd/system/ssh.socket.d/hotdish.conf
  local nft_file="$ETC_DIR/hotdish.nft" nft_new="$TRIAL_DIR/hotdish.nft"
  local rollback="$ROLLBACK_DIR/rollback.sh" backup="$ROLLBACK_DIR/previous"
  refuse_symlink "$dropin"
  refuse_symlink "$socket_etc"
  refuse_symlink "$nft_file"

  local socket_mode=0 ssh_content socket_content=""
  if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
    socket_mode=1
  fi
  ssh_content="PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password"
  if [ "$socket_mode" -eq 1 ]; then
    socket_content="[Socket]
ListenStream=
ListenStream=$tsip:22
FreeBind=yes"
  else
    ssh_content="$ssh_content
ListenAddress $tsip"
    if write_if_changed /etc/sysctl.d/91-hotdish-ssh.conf "net.ipv4.ip_nonlocal_bind = 1"; then
      log "let sshd bind the tailscale address before tailscale is up at boot"
    fi
    sysctl -q -w net.ipv4.ip_nonlocal_bind=1 >/dev/null || true
  fi

  rm -rf "$TRIAL_DIR"
  install -d -m 0700 "$TRIAL_DIR" || die "couldn't make $TRIAL_DIR"
  nft_rules >"$nft_new" || die "couldn't write the firewall rules"
  nft -c -f "$nft_new" || die "nft rejected the firewall rules"

  local changed=0 ssh_changed=0
  if [ "$(cat "$dropin" 2>/dev/null || true)" != "$ssh_content" ]; then
    changed=1
    ssh_changed=1
  fi
  if [ "$socket_mode" -eq 1 ] && [ "$(cat "$socket_etc" 2>/dev/null || true)" != "$socket_content" ]; then
    changed=1
    ssh_changed=1
  fi
  if ! cmp -s "$nft_new" "$nft_file" || ! nft list table inet hotdish >/dev/null 2>&1; then
    changed=1
  fi
  if [ "$changed" -eq 0 ]; then
    persist_firewall
    log "the ssh lockdown and firewall are already in place"
    rm -rf "$TRIAL_DIR"
    return 0
  fi

  install -d -m 0700 "$ROLLBACK_DIR" || die "couldn't make $ROLLBACK_DIR"
  rm -rf "$backup"
  install -d -m 0700 "$backup" || die "couldn't make $backup"
  if nft list table inet hotdish >/dev/null 2>&1; then
    { printf 'delete table inet hotdish\n'; nft list table inet hotdish; } >"$backup/nft.before" || die "couldn't save the current firewall, not touching it"
  else
    printf 'table inet hotdish\ndelete table inet hotdish\n' >"$backup/nft.before" || die "couldn't save the current firewall, not touching it"
  fi
  if [ -e "$dropin" ]; then
    cp -p "$dropin" "$backup/sshd.conf" || die "couldn't back up $dropin, not touching it"
  fi
  if [ -e "$socket_etc" ]; then
    cp -p "$socket_etc" "$backup/socket.conf" || die "couldn't back up $socket_etc, not touching it"
  fi
  write_rollback_script "$rollback" "$dropin" "$socket_etc" "$socket_run" "$backup" || die "couldn't write the rollback script, not touching anything"
  rm -f "$CONFIRM_FILE" "$LOCKDOWN_DECISION"

  if [ "$ssh_changed" -eq 1 ]; then
    if ! { mkdir -p "$(dirname "$dropin")" && printf '%s\n' "$ssh_content" >"$dropin"; }; then
      "$rollback" now || true
      die "couldn't write $dropin"
    fi
    if [ "$socket_mode" -eq 1 ]; then
      if ! { mkdir -p "$(dirname "$socket_run")" && printf '%s\n' "$socket_content" >"$socket_run"; }; then
        "$rollback" now || true
        die "couldn't write $socket_run"
      fi
      rm -f "$socket_etc"
    fi
    install -d -m 0755 /run/sshd
    if ! sshd -t; then
      "$rollback" now
      die "sshd rejected the new configuration, the old one is back"
    fi
  fi

  log "applying the firewall and ssh lockdown as a trial, it rolls itself back unless you confirm"
  setsid nohup "$rollback" >/dev/null 2>&1 &
  local rollback_pid=$!
  if ! nft -f "$nft_new"; then
    "$rollback" now || true
    kill "$rollback_pid" 2>/dev/null || true
    rm -rf "$TRIAL_DIR"
    warn "the firewall rules wouldn't load, everything was put back"
    return 1
  fi
  if [ "$ssh_changed" -eq 1 ]; then
    systemctl daemon-reload || true
    systemctl restart ssh.socket 2>/dev/null || true
    if ! { systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service 2>/dev/null; } && [ "$socket_mode" -eq 0 ]; then
      "$rollback" now || true
      kill "$rollback_pid" 2>/dev/null || true
      rm -rf "$TRIAL_DIR"
      warn "ssh wouldn't restart with the new settings, everything was put back"
      return 1
    fi
  fi
  if [ "$user" = root ]; then
    log "now open a second terminal, connect over tailscale and run: ssh -t root@$tsip touch $CONFIRM_FILE"
  else
    log "now open a second terminal, connect over tailscale and run: ssh -t $user@$tsip sudo touch $CONFIRM_FILE"
  fi
  log "if that works, the lockdown stays. if you can't connect, do nothing and it undoes itself in about two and a half minutes"
  local waited=0
  while [ "$waited" -lt "$TRIAL_SECONDS" ]; do
    if [ -e "$CONFIRM_FILE" ]; then
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
  if [ -e "$CONFIRM_FILE" ] && decide_to_keep; then
    kill "$rollback_pid" 2>/dev/null || true
    if [ "$socket_mode" -eq 1 ] && [ -f "$socket_run" ]; then
      if ! { mkdir -p "$(dirname "$socket_etc")" && install -m 0644 -o root -g root -T "$socket_run" "$socket_etc"; }; then
        warn "couldn't save the ssh listener to $socket_etc, it will go away at the next reboot"
        return 1
      fi
      rm -f "$socket_run"
      systemctl daemon-reload || true
    fi
    if ! install -m 0644 -o root -g root -T "$nft_new" "$nft_file"; then
      warn "couldn't save the firewall rules to $nft_file, they will go away at the next reboot"
      return 1
    fi
    rm -f "$CONFIRM_FILE"
    rm -rf "$TRIAL_DIR"
    persist_firewall
    log "confirmed, the lockdown stays"
    return 0
  fi
  "$rollback" now || true
  kill "$rollback_pid" 2>/dev/null || true
  rm -rf "$TRIAL_DIR"
  warn "nothing confirmed in time, the firewall and ssh changes were undone"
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
  if [ "$USE_TAILSCALE" -eq 1 ] && ! tailscale_running; then
    warn "tailscale isn't running, skipping hardening because the lockdown only lets tailscale in"
    return
  fi
  if ! systemctl is-active --quiet hotdish.service; then
    warn "hotdish isn't running, skipping hardening until it is"
    return
  fi
  harden_sysctl_and_logs
  if [ "$ROLE" = agent ]; then
    log "the panel locks ssh and the firewall down once this host connects, and undoes it by itself if it can't reach the host afterwards"
    return
  fi
  if [ "$USE_TAILSCALE" -eq 0 ]; then
    if [ "$ROLE" = all ]; then
      log "without tailscale the ssh lockdown and firewall are up to you. open the panel, go to Hosts, open local, then Maintenance and Security, pick who may use ssh and press Harden this host"
    else
      log "without tailscale the ssh lockdown and firewall on this machine are up to you. the panel only hardens the hosts it manages"
      log "keep ssh to keys only, and let in only ssh, port $AGENT_PORT for your hosts, and whatever your reverse proxy needs"
    fi
    return
  fi
  if ! confirm_out_of_band; then
    warn "no out of band access confirmed, so the ssh lockdown and firewall are skipped. rerun with --confirm-oob once you have ipmi or a rescue console"
    return
  fi
  harden_ssh_and_firewall || warn "the ssh lockdown and firewall aren't in place"
}

finish() {
  log "done, hotdish is installed and running"
  if [ "$ROLE" != agent ]; then
    if [ "$USE_TAILSCALE" -eq 1 ]; then
      log "the panel listens on $LISTEN:$PORT. reach it with tailscale serve or an ssh tunnel"
    else
      log "the panel listens on $LISTEN:$PORT. reach it with an ssh tunnel, or put a reverse proxy with https in front of it (see the readme)"
    fi
    if [ -z "$IMPORT_FILE" ] && [ "$IMPORT_S3" -eq 0 ]; then
      log "open that address in a browser and create your account. the first visit gets to claim the panel, so do it before anyone else can reach the port"
    fi
  fi
  log "hotdish doctor will tell you if anything on this host looks off"
}

absolute_paths() {
  local name value
  for name in BINARY_OVERRIDE DEPLOY_DIR_OVERRIDE IMPORT_FILE RECOVERY_KIT; do
    value=${!name}
    [ -n "$value" ] || continue
    printf -v "$name" '%s' "$(realpath -m -- "$value")"
  done
}

main() {
  parse_args "$@"
  absolute_paths
  cd /
  trap cleanup EXIT
  preflight
  install_packages
  fetch_release
  if runs_host; then
    setup_zfs
  fi
  create_user_and_dirs
  keep_tailscale_ssh_choice
  save_token
  if runs_host; then
    install_helper
    make_kernels_readable
    configure_libvirt_and_patching
    choose_bridge
  fi
  install_binary
  fetch_cloud_image
  join_tailscale
  import_state
  store_bridge
  enroll_agent
  install_service
  check_health
  harden
  finish
}

main "$@"
