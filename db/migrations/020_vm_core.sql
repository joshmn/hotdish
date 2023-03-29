CREATE UNIQUE INDEX vms_name_unique ON vms (name);

INSERT INTO scripts (name, body, builtin) VALUES ('Guest baseline', '#!/bin/bash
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
', 1);
