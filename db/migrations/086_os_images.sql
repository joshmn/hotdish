INSERT OR IGNORE INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package)
VALUES
  ('ubuntu-22.04', 'amd64', 'ubuntu', '22.04', 'ubuntu22.04',
   'https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img',
   'https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS',
   'images/jammy-server-cloudimg-amd64.img', 'ubuntu', 'qemu-guest-agent'),
  ('ubuntu-22.04-arm64', 'arm64', 'ubuntu', '22.04', 'ubuntu22.04',
   'https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-arm64.img',
   'https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS',
   'images/jammy-server-cloudimg-arm64.img', 'ubuntu', 'qemu-guest-agent'),
  ('debian-13', 'amd64', 'debian', '13', 'debian13',
   'https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2',
   'https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS',
   'images/debian-13-genericcloud-amd64.qcow2', 'debian', 'qemu-guest-agent'),
  ('debian-13-arm64', 'arm64', 'debian', '13', 'debian13',
   'https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.qcow2',
   'https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS',
   'images/debian-13-genericcloud-arm64.qcow2', 'debian', 'qemu-guest-agent'),
  ('debian-12', 'amd64', 'debian', '12', 'debian12',
   'https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2',
   'https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS',
   'images/debian-12-genericcloud-amd64.qcow2', 'debian', 'qemu-guest-agent'),
  ('debian-12-arm64', 'arm64', 'debian', '12', 'debian12',
   'https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.qcow2',
   'https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS',
   'images/debian-12-genericcloud-arm64.qcow2', 'debian', 'qemu-guest-agent'),
  ('almalinux-10', 'amd64', 'almalinux', '10', 'almalinux10',
   'https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/AlmaLinux-10-GenericCloud-latest.x86_64.qcow2',
   'https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/CHECKSUM',
   'images/AlmaLinux-10-GenericCloud-latest.x86_64.qcow2', 'almalinux', 'qemu-guest-agent'),
  ('almalinux-10-arm64', 'arm64', 'almalinux', '10', 'almalinux10',
   'https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/AlmaLinux-10-GenericCloud-latest.aarch64.qcow2',
   'https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/CHECKSUM',
   'images/AlmaLinux-10-GenericCloud-latest.aarch64.qcow2', 'almalinux', 'qemu-guest-agent'),
  ('almalinux-9', 'amd64', 'almalinux', '9', 'almalinux9',
   'https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2',
   'https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/CHECKSUM',
   'images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2', 'almalinux', 'qemu-guest-agent'),
  ('almalinux-9-arm64', 'arm64', 'almalinux', '9', 'almalinux9',
   'https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/AlmaLinux-9-GenericCloud-latest.aarch64.qcow2',
   'https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/CHECKSUM',
   'images/AlmaLinux-9-GenericCloud-latest.aarch64.qcow2', 'almalinux', 'qemu-guest-agent'),
  ('rocky-10', 'amd64', 'rocky', '10', 'rocky10',
   'https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2',
   'https://dl.rockylinux.org/pub/rocky/10/images/x86_64/CHECKSUM',
   'images/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2', 'rocky', 'qemu-guest-agent'),
  ('rocky-10-arm64', 'arm64', 'rocky', '10', 'rocky10',
   'https://dl.rockylinux.org/pub/rocky/10/images/aarch64/Rocky-10-GenericCloud-Base.latest.aarch64.qcow2',
   'https://dl.rockylinux.org/pub/rocky/10/images/aarch64/CHECKSUM',
   'images/Rocky-10-GenericCloud-Base.latest.aarch64.qcow2', 'rocky', 'qemu-guest-agent'),
  ('rocky-9', 'amd64', 'rocky', '9', 'rocky9',
   'https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2',
   'https://dl.rockylinux.org/pub/rocky/9/images/x86_64/CHECKSUM',
   'images/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2', 'rocky', 'qemu-guest-agent'),
  ('rocky-9-arm64', 'arm64', 'rocky', '9', 'rocky9',
   'https://dl.rockylinux.org/pub/rocky/9/images/aarch64/Rocky-9-GenericCloud-Base.latest.aarch64.qcow2',
   'https://dl.rockylinux.org/pub/rocky/9/images/aarch64/CHECKSUM',
   'images/Rocky-9-GenericCloud-Base.latest.aarch64.qcow2', 'rocky', 'qemu-guest-agent'),
  ('fedora-45', 'amd64', 'fedora', '45', 'fedora45',
   'https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2',
   'https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-45-1.4-x86_64-CHECKSUM',
   'images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2', 'fedora', 'qemu-guest-agent'),
  ('fedora-45-arm64', 'arm64', 'fedora', '45', 'fedora45',
   'https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2',
   'https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-45-1.4-aarch64-CHECKSUM',
   'images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2', 'fedora', 'qemu-guest-agent');

DELETE FROM settings WHERE key = 'vm.username' AND value = 'ubuntu';

UPDATE scripts SET body = '#!/bin/bash
set -euo pipefail

if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=600 update -y
  apt-get -o DPkg::Lock::Timeout=600 install -y unattended-upgrades ufw

  echo "unattended-upgrades unattended-upgrades/enable_auto_updates boolean true" | debconf-set-selections
  dpkg-reconfigure -f noninteractive unattended-upgrades
  systemctl enable --now unattended-upgrades

  ufw default deny incoming
  ufw default allow outgoing
  ufw allow 80/tcp
  ufw allow 443/tcp
  ufw allow in on tailscale0 to any port 22
  ufw --force enable
elif command -v dnf >/dev/null 2>&1; then
  dnf -y install dnf-automatic firewalld

  if [ -f /etc/dnf/automatic.conf ]; then
    sed -i -E ''s/^apply_updates *=.*/apply_updates = yes/'' /etc/dnf/automatic.conf
  else
    printf ''[commands]\napply_updates = yes\n'' > /etc/dnf/automatic.conf
  fi
  systemctl enable --now dnf-automatic.timer 2>/dev/null || systemctl enable --now dnf5-automatic.timer

  systemctl enable --now firewalld
  zone=$(firewall-cmd --get-default-zone)
  for service in ssh cockpit dhcpv6-client; do firewall-cmd --permanent --zone="$zone" --remove-service="$service" >/dev/null 2>&1 || true; done
  firewall-cmd --permanent --zone="$zone" --add-service=http --add-service=https
  firewall-cmd --permanent --get-zones | grep -qw tailscale || firewall-cmd --permanent --new-zone=tailscale
  firewall-cmd --permanent --zone=tailscale --add-interface=tailscale0
  firewall-cmd --permanent --zone=tailscale --add-service=ssh
  firewall-cmd --reload
else
  echo "the guest baseline knows apt and dnf, and this system has neither" >&2
  exit 1
fi
'
WHERE builtin = 1 AND name = 'Guest baseline' AND body = '#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get -o DPkg::Lock::Timeout=600 update -y
apt-get -o DPkg::Lock::Timeout=600 install -y unattended-upgrades ufw

echo "unattended-upgrades unattended-upgrades/enable_auto_updates boolean true" | debconf-set-selections
dpkg-reconfigure -f noninteractive unattended-upgrades
systemctl enable --now unattended-upgrades

ufw default deny incoming
ufw default allow outgoing
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow in on tailscale0 to any port 22
ufw --force enable
';
