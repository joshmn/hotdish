module Hotdish
  module GuestWatchdog
    CONFIG = "[Manager]\nRuntimeWatchdogSec=30s\nRebootWatchdogSec=2min\n"

    SCRIPT = <<-SH
      #!/bin/sh
      modprobe i6300esb 2>/dev/null && exit 0
      os_id=
      if [ -r /etc/os-release ]; then os_id=$(. /etc/os-release && echo "$ID"); fi
      if [ "$os_id" = ubuntu ] && command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=600 "linux-modules-extra-$(uname -r)" || true
      elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "kernel-modules-$(uname -r)" || true
      fi
      modprobe i6300esb 2>/dev/null || true
      exit 0

      SH

    UNIT = <<-UNIT
      [Unit]
      Description=Hot Dish watchdog driver
      Wants=network-online.target
      After=network-online.target

      [Service]
      Type=oneshot
      ExecStart=/usr/local/sbin/hotdish-watchdog
      TimeoutStartSec=15min

      [Install]
      WantedBy=multi-user.target

      UNIT
  end
end
