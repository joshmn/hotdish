#!/usr/bin/env bash
set -uo pipefail

BIN_PATH=/usr/local/bin/hotdish
LIB_DIR=/usr/local/lib/hotdish
ETC_DIR=/etc/hotdish
STATE_DIR=/var/lib/hotdish
UNIT_PATH=/etc/systemd/system/hotdish.service
SUDOERS_PATH=/etc/sudoers.d/hotdish
KEEP_BRIDGE=0
DELETE_VMS=0
ASSUME_YES=0

log() { printf 'hotdish: %s\n' "$*"; }
die() { printf 'hotdish: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'TEXT'
usage: hotdish uninstall [options]

takes hotdish off this machine and puts back what the installer changed.
it deletes /etc/hotdish and /var/lib/hotdish (the panel database, keys, vm disks and images).
if hotdish made the zfs dataset for vm storage, that goes too. backups already in S3 are not touched.

  --keep-bridge   keep the br0 network bridge and the netplan config that made it
  --delete-vms    also delete the vms whose disks live in /var/lib/hotdish
  --yes           skip the question
TEXT
}

for arg in "$@"; do
  case "$arg" in
    --keep-bridge) KEEP_BRIDGE=1 ;;
    --delete-vms) DELETE_VMS=1 ;;
    --yes | -y) ASSUME_YES=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option $arg, try --help" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "run this as root: sudo hotdish uninstall"
cd /

hotdish_vms() {
  command -v virsh >/dev/null 2>&1 || return 0
  local name
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if virsh -c qemu:///system domblklist "$name" --details 2>/dev/null | grep -q "$STATE_DIR/host/"; then
      printf '%s\n' "$name"
    fi
  done < <(virsh -c qemu:///system list --all --name 2>/dev/null)
}

mapfile -t vms < <(hotdish_vms)
if [ "${#vms[@]}" -gt 0 ] && [ "$DELETE_VMS" -eq 0 ]; then
  die "these vms still have their disks in $STATE_DIR: ${vms[*]}. delete them from the panel first, or run again with --delete-vms and they go too"
fi

if [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; then
  printf 'this removes hotdish from %s and deletes %s and %s' "$(hostname)" "$ETC_DIR" "$STATE_DIR"
  [ "${#vms[@]}" -gt 0 ] && printf ', including these vms: %s' "${vms[*]}"
  printf '. type yes to go ahead: '
  read -r answer
  [ "$answer" = yes ] || die "you didn't type yes, so nothing was changed"
fi

for vm in "${vms[@]}"; do
  log "deleting vm $vm"
  virsh -c qemu:///system destroy "$vm" >/dev/null 2>&1 || true
  virsh -c qemu:///system undefine "$vm" --nvram --managed-save --snapshots-metadata >/dev/null 2>&1 \
    || virsh -c qemu:///system undefine "$vm" --managed-save --snapshots-metadata >/dev/null 2>&1 || true
done

if command -v virsh >/dev/null 2>&1; then
  while IFS= read -r net; do
    case "$net" in
      hd-priv-*)
        virsh -c qemu:///system net-destroy "$net" >/dev/null 2>&1 || true
        virsh -c qemu:///system net-undefine "$net" >/dev/null 2>&1 || true
        log "removed private network $net"
        ;;
    esac
  done < <(virsh -c qemu:///system net-list --all --name 2>/dev/null)
fi

if systemctl list-unit-files hotdish.service >/dev/null 2>&1; then
  systemctl disable --now hotdish.service >/dev/null 2>&1 || true
  log "stopped and disabled the hotdish service"
fi
systemctl stop hotdish-bridge-rollback.timer hotdish-bridge-rollback.service >/dev/null 2>&1 || true

rm -f "$UNIT_PATH" "$SUDOERS_PATH" /root/hotdish-bridge-rollback.sh
rm -rf "$LIB_DIR"
log "removed the systemd unit, the root helper and its sudoers file"

if nft list table inet hotdish >/dev/null 2>&1; then
  nft delete table inet hotdish && log "removed the hotdish firewall table"
fi
for table in $(nft list tables ip6 2>/dev/null | awk '$3 ~ /^hdvm6_/ {print $3}'); do
  nft delete table ip6 "$table" 2>/dev/null || true
done
systemctl disable hotdish-vm6-firewall.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/hotdish-vm6-firewall.service
if [ -f /etc/nftables.conf ] && grep -qF 'include "/etc/hotdish/hotdish.nft"' /etc/nftables.conf; then
  sed -i '\|include "/etc/hotdish/hotdish.nft"|d' /etc/nftables.conf
fi

ssh_changed=0
for file in /etc/ssh/sshd_config.d/10-hotdish.conf /etc/systemd/system/ssh.socket.d/hotdish.conf /run/systemd/system/ssh.socket.d/hotdish.conf; do
  if [ -e "$file" ]; then
    rm -f "$file"
    ssh_changed=1
  fi
done

virt_aa_local=/etc/apparmor.d/local/usr.lib.libvirt.virt-aa-helper
if [ -f "$virt_aa_local" ] && grep -qxF '  /var/lib/hotdish/host/disks/* r,' "$virt_aa_local"; then
  sed -i '\|^  /var/lib/hotdish/host/disks/\* r,$|d' "$virt_aa_local"
  apparmor_parser -r /etc/apparmor.d/usr.lib.libvirt.virt-aa-helper >/dev/null 2>&1 || true
fi

journal_changed=0
[ -e /etc/systemd/journald.conf.d/90-hotdish.conf ] && journal_changed=1
rm -f /etc/systemd/journald.conf.d/90-hotdish.conf /etc/modules-load.d/hotdish.conf /etc/kernel/postinst.d/zz-hotdish-vmlinuz
sysctl_changed=0
if [ -e /etc/sysctl.d/90-hotdish.conf ] || [ -e /etc/sysctl.d/91-hotdish-vm-firewall.conf ] || [ -e /etc/sysctl.d/92-hotdish-ipv6.conf ]; then
  sysctl_changed=1
  rm -f /etc/sysctl.d/90-hotdish.conf /etc/sysctl.d/91-hotdish-vm-firewall.conf /etc/sysctl.d/92-hotdish-ipv6.conf
  sysctl --system >/dev/null 2>&1 || true
  log "removed hotdish's sysctl files"
fi

for kernel in /boot/vmlinuz-*; do
  [ -e "$kernel" ] || continue
  if dpkg-statoverride --list "$kernel" >/dev/null 2>&1; then
    dpkg-statoverride --remove "$kernel" >/dev/null 2>&1 || true
    chmod 0600 "$kernel" 2>/dev/null || true
  fi
done

systemctl daemon-reload
[ "$journal_changed" -eq 1 ] && { systemctl restart systemd-journald >/dev/null 2>&1 || true; }
if [ "$ssh_changed" -eq 1 ]; then
  systemctl restart ssh.socket >/dev/null 2>&1 || true
  systemctl restart ssh.service >/dev/null 2>&1 || true
  log "removed hotdish's ssh lockdown and restarted ssh"
fi
if [ "$sysctl_changed" -eq 1 ] && systemctl is-active --quiet docker.service; then
  systemctl restart docker.service >/dev/null 2>&1 && log "restarted docker so its networking comes back"
fi

zfs_dataset=""
if command -v zfs >/dev/null 2>&1; then
  zfs_dataset=$({ zfs list -H -t filesystem -o name,mountpoint 2>/dev/null || true; } | awk -F'\t' -v dir="$STATE_DIR/host" '$2 == dir { print $1; exit }')
fi
if [ -n "$zfs_dataset" ] && [ "$(zfs get -H -o value hotdish:managed "$zfs_dataset" 2>/dev/null)" = yes ]; then
  if zfs destroy -r "$zfs_dataset"; then
    log "destroyed the zfs dataset $zfs_dataset"
  else
    log "couldn't destroy the zfs dataset $zfs_dataset. do it yourself with: zfs destroy -r $zfs_dataset"
  fi
  rm -f /etc/modprobe.d/hotdish-zfs.conf
elif [ -n "$zfs_dataset" ]; then
  rm -rf "${STATE_DIR:?}/host/"* "${STATE_DIR:?}/host/".[!.]* 2>/dev/null
  zfs unmount "$zfs_dataset" >/dev/null 2>&1 || true
  log "emptied the zfs dataset $zfs_dataset but kept the dataset itself, since hotdish didn't create it"
fi

rm -f "$BIN_PATH"
rm -rf "$ETC_DIR" "$STATE_DIR"
if id hotdish >/dev/null 2>&1; then
  userdel hotdish >/dev/null 2>&1 || true
  getent group hotdish >/dev/null 2>&1 && groupdel hotdish >/dev/null 2>&1 || true
fi
log "removed the hotdish user, the binary, $ETC_DIR and $STATE_DIR"

backup=$(ls -d /etc/netplan/hotdish-backup-* 2>/dev/null | tail -n 1 || true)
if [ "$KEEP_BRIDGE" -eq 0 ] && [ -n "$backup" ] && [ -e /etc/netplan/60-hotdish-bridge.yaml ]; then
  cp -a "$backup"/*.yaml /etc/netplan/ 2>/dev/null || true
  rm -f /etc/netplan/60-hotdish-bridge.yaml
  if [ -e "$backup/cloud-init-flag-created" ]; then
    rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  elif [ -e "$backup/cloud-init-disable.bak" ]; then
    cp -a "$backup/cloud-init-disable.bak" /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  fi
  rm -rf "$backup"
  log "putting the old network back in 5 seconds. an ssh session over this machine's own address drops for a moment and comes back on the same address"
  systemd-run --quiet --unit=hotdish-unbridge --on-active=5 /bin/sh -c 'ip link set br0 down 2>/dev/null; ip link delete br0 2>/dev/null; netplan apply' >/dev/null 2>&1 \
    || { ip link delete br0 2>/dev/null; netplan apply; }
fi

log "done. the packages it installed (libvirt, qemu, tailscale) are still here. remove them with apt if you don't want them, and run tailscale logout to take this machine off your tailnet"
log "if this machine was added to a panel as a host, remove it on the panel's Hosts page too"
