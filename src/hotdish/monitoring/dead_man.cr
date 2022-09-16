require "http/client"
require "./monitoring"

module Hotdish
  module Monitoring
    module DeadMan
      TIMEOUT      = 10.seconds
      MIN_INTERVAL = 10

      @@last_ping : Int64 = 0

      def self.configured? : Bool
        Webhook.valid_url?(Settings.string("deadman.url"))
      end

      def self.start : Nil
        Runtime.every(5.seconds, "monitoring-deadman") { tick }
      end

      def self.tick(now : Int64 = Monitoring.now_unix) : Bool
        return false unless configured?
        interval = {Settings.int("deadman.interval_seconds"), MIN_INTERVAL}.max
        return false if now - @@last_ping < interval
        @@last_ping = now
        ping
      end

      def self.reset! : Nil
        @@last_ping = 0
      end

      def self.ping : Bool
        return false unless configured?
        url = Settings.string("deadman.url").strip
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = TIMEOUT
        client.read_timeout = TIMEOUT
        client.write_timeout = TIMEOUT
        begin
          response = client.get(uri.request_target)
          if response.status_code < 400
            true
          else
            Log.warn { "dead man's switch URL answered #{response.status_code}" }
            false
          end
        ensure
          client.close
        end
      rescue error
        Log.warn { "dead man's switch ping failed: #{error.message}" }
        false
      end
    end
  end
end
