require "json"

module Hotdish
  module GuestIntegrations
    class Signoz < Integration
      module Config
        def self.build(vm_name : String, vm_uuid : String?, host_name : String, endpoint : String, key : String?) : String
          headers = key ? "\n    headers:\n      #{KEY_HEADER}: #{key.to_json}" : ""
          host_id = vm_uuid ? "\n      - key: host.id\n        value: #{vm_uuid.to_json}\n        action: upsert" : ""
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
                  value: #{vm_name.to_json}
                  action: upsert#{host_id}
                - key: hotdish.vm
                  value: #{vm_name.to_json}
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
      end
    end
  end
end
