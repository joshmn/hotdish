#!/usr/bin/env bash
set -euo pipefail

machine="${1:-hotdish-lab}"

orbctl run -m "$machine" sudo bash -s <<'SETUP'
set -euo pipefail
ip link show br0 >/dev/null 2>&1 || ip link add br0 type bridge
ip addr show br0 | grep -q 10.77.0.1 || ip addr add 10.77.0.1/24 dev br0
ip link set br0 up
echo net.ipv4.ip_forward=1 > /etc/sysctl.d/90-hotdish-lab.conf
sysctl -qw net.ipv4.ip_forward=1
nft list table ip hotdishlab >/dev/null 2>&1 || nft -f - <<NFT
table ip hotdishlab {
  chain post { type nat hook postrouting priority 100; ip saddr 10.77.0.0/24 oifname != "br0" masquerade; }
}
NFT
echo "lab bridge br0 is up at 10.77.0.1/24, with nat out to the network"
SETUP
