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
        [StagedFile.new("hotdish.yaml", Config.build(vm.name, vm.uuid, host_name, Signoz.endpoint, Signoz.ingestion_key), 0o600)]
      end

      def install_script : String
        Scripts::INSTALL
      end

      def remove_script : String
        Scripts::REMOVE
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

require "./signoz/config"
require "./signoz/scripts"
