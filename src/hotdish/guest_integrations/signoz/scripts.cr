module Hotdish
  module GuestIntegrations
    class Signoz < Integration
      module Scripts
        INSTALL = <<-BASH
          #!/bin/bash
          set -euo pipefail
          stage="$1"
          version=#{VERSION}
          arch=$(dpkg --print-architecture)
          case "$arch" in
            amd64) sum=#{CHECKSUMS["amd64"]} ;;
            arm64) sum=#{CHECKSUMS["arm64"]} ;;
            *) echo "there's no OpenTelemetry Collector package for $arch"; exit 1 ;;
          esac
          current=$(dpkg-query -W -f='${Version}' otelcol-contrib 2>/dev/null || true)
          if [ "$current" != "$version" ]; then
            deb="$stage/otelcol-contrib_${version}_linux_${arch}.deb"
            echo "downloading otelcol-contrib $version for $arch"
            curl -fsSL --retry 3 --connect-timeout 20 -o "$deb" "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${version}/otelcol-contrib_${version}_linux_${arch}.deb"
            echo "$sum  $deb" | sha256sum -c --quiet -
            DEBIAN_FRONTEND=noninteractive dpkg -i "$deb"
          else
            echo "otelcol-contrib $version is already installed"
          fi
          if [ ! -d /var/log/journal ]; then
            install -d -m 2755 -g systemd-journal /var/log/journal
            systemd-tmpfiles --create --prefix /var/log/journal
            journalctl --flush
          fi
          install -d -m 0755 /etc/systemd/system/otelcol-contrib.service.d
          cat > /etc/systemd/system/otelcol-contrib.service.d/hotdish.conf <<'UNIT'
          [Service]
          SupplementaryGroups=systemd-journal
          ExecStart=
          ExecStart=/usr/bin/otelcol-contrib --config=#{CONFIG}
          UNIT
          install -m 0640 -o root -g otelcol-contrib "$stage/hotdish.yaml" #{CONFIG}
          /usr/bin/otelcol-contrib validate --config=#{CONFIG}
          systemctl daemon-reload
          systemctl enable otelcol-contrib >/dev/null 2>&1
          systemctl restart otelcol-contrib
          sleep 5
          if ! systemctl is-active --quiet otelcol-contrib; then
            echo "the collector didn't stay running, its last 40 log lines follow"
            journalctl -u otelcol-contrib -n 40 --no-pager
            exit 1
          fi
          echo "the collector is running and sending to SigNoz"

          BASH

        REMOVE = <<-BASH
          #!/bin/bash
          set -euo pipefail
          if dpkg-query -W otelcol-contrib >/dev/null 2>&1; then
            systemctl disable --now otelcol-contrib >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive dpkg --purge otelcol-contrib
            echo "removed otelcol-contrib"
          else
            echo "otelcol-contrib wasn't installed"
          fi
          rm -rf /etc/systemd/system/otelcol-contrib.service.d
          rm -f #{CONFIG}
          systemctl daemon-reload

          BASH
      end
    end
  end
end
