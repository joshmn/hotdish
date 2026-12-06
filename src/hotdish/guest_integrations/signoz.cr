require "http/client"
require "json"
require "uri"

module Hotdish
  module GuestIntegrations
    class Signoz < Integration
      VERSION   = "0.166.0"
      CHECKSUMS = {
        "amd64" => "004813c6eac6f7e5d5d7d50dd3376afbd73610993600e9fccd4e17291e79e9b5",
        "arm64" => "160d79c371af6eb7efecba97960d1fb90f6b891ce15cc98f4a320d16f6a1fb41",
      }
      TIMEOUT    = 10.seconds
      CONFIG     = "/etc/otelcol-contrib/hotdish.yaml"
      KEY_HEADER = "signoz-ingestion-key"

      def id : String
        "signoz"
      end

      def title : String
        "SigNoz"
      end

      def summary : String
        "Sends this VM's CPU, load, memory, paging, process, disk, filesystem and network metrics, plus its system journal, to SigNoz through the OpenTelemetry Collector. Apps on the VM can also send traces, metrics and logs to localhost:4317 (gRPC) or localhost:4318 (HTTP), and the collector forwards them."
      end

      def version : String
        VERSION
      end

      def settings_card : String
        "signoz"
      end

      def self.endpoint : String
        Settings.string("signoz.endpoint").strip.rstrip('/')
      end

      def self.ingestion_key : String?
        Settings.secret("signoz.ingestion_key").try(&.strip).presence
      end

      def configured? : Bool
        !Signoz.endpoint.empty?
      end

      def settings_fingerprint : String
        "#{Signoz.endpoint}\n#{Signoz.ingestion_key}"
      end

      def secrets : Array(String)
        Signoz.ingestion_key.try { |key| [key] } || [] of String
      end

      def staged_files(vm : VMs::VM, host_name : String) : Array(StagedFile)
        raise Error.new("SigNoz has no endpoint yet. Add one under Settings, Integrations, SigNoz") unless configured?
        [StagedFile.new("hotdish.yaml", Signoz.config(vm, host_name, Signoz.endpoint, Signoz.ingestion_key), 0o600)]
      end

      def self.config(vm : VMs::VM, host_name : String, endpoint : String, key : String?) : String
        headers = key ? "\n    headers:\n      #{KEY_HEADER}: #{key.to_json}" : ""
        host_id = vm.uuid ? "\n      - key: host.id\n        value: #{vm.uuid.to_json}\n        action: upsert" : ""
        <<-YAML
        receivers:
          otlp:
            protocols:
              grpc:
                endpoint: 127.0.0.1:4317
              http:
                endpoint: 127.0.0.1:4318
          hostmetrics:
            collection_interval: 60s
            scrapers:
              cpu: {}
              disk: {}
              load: {}
              filesystem: {}
              memory: {}
              network: {}
              paging: {}
              processes: {}
          journald:
            directory: /var/log/journal
            start_at: end
            priority: info
            convert_to_semantic_conventions: true
        processors:
          resourcedetection:
            detectors: [system]
            system:
              hostname_sources: [os]
          resource:
            attributes:
              - key: host.name
                value: #{vm.name.to_json}
                action: upsert#{host_id}
              - key: hotdish.vm
                value: #{vm.name.to_json}
                action: upsert
              - key: hotdish.host
                value: #{host_name.to_json}
                action: upsert
          batch:
            send_batch_size: 1000
            timeout: 10s
        exporters:
          otlphttp:
            endpoint: #{endpoint.to_json}#{headers}
        service:
          pipelines:
            metrics:
              receivers: [otlp, hostmetrics]
              processors: [resourcedetection, resource, batch]
              exporters: [otlphttp]
            traces:
              receivers: [otlp]
              processors: [resourcedetection, resource, batch]
              exporters: [otlphttp]
            logs:
              receivers: [otlp, journald]
              processors: [resourcedetection, resource, batch]
              exporters: [otlphttp]

        YAML
      end

      def install_script : String
        <<-BASH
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
      end

      def remove_script : String
        <<-BASH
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

      def self.test : {Bool, String}
        url = endpoint
        return {false, "Add an endpoint first."} if url.empty?
        uri = URI.parse("#{url}/v1/logs")
        headers = HTTP::Headers{"Content-Type" => "application/json"}
        ingestion_key.try { |key| headers[KEY_HEADER] = key }
        client = HTTP::Client.new(uri)
        client.connect_timeout = TIMEOUT
        client.read_timeout = TIMEOUT
        client.write_timeout = TIMEOUT
        begin
          response = client.post(uri.request_target, headers: headers, body: %({"resourceLogs":[]}))
          case response.status_code
          when 200..299
            {true, "SigNoz accepted a test request at #{uri}."}
          when 401, 403
            {false, "SigNoz answered #{response.status_code}, so the ingestion key is wrong or missing."}
          when 404
            {false, "#{uri} answered 404. Use the address without /v1/logs, like https://ingest.us.signoz.cloud:443 or http://signoz.example.com:4318."}
          else
            {false, "#{uri} answered #{response.status_code}."}
          end
        ensure
          client.close
        end
      rescue URI::Error
        {false, "That endpoint isn't a URL Hot Dish can read."}
      rescue error : IO::Error | Socket::Error
        {false, "Couldn't reach #{endpoint}: #{error.message}"}
      end
    end
  end
end
