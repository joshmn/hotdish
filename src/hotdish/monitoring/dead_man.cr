require "http/client"
require "./monitoring"

module Hotdish
  module Monitoring
    class DeadMan
      TIMEOUT      = 10.seconds
      MIN_INTERVAL = 10

      @last_ping : Int64 = 0
      @holding : Array(String) = [] of String

      def configured? : Bool
        Webhook.valid_url?(Settings.string("deadman.url"))
      end

      def start : Nil
        Runtime.every(5.seconds, "monitoring-deadman") { tick }
      end

      def quiet_hosts(now : Int64 = Monitoring.now_unix) : Array(String)
        Engine.quiet_hosts(now).map { |(_id, name, _silent)| name }
      end

      def healthy?(now : Int64 = Monitoring.now_unix) : Bool
        quiet_hosts(now).empty?
      end

      def tick(now : Int64 = Monitoring.now_unix) : Bool
        return false unless configured?
        interval = {Settings.int("deadman.interval_seconds"), MIN_INTERVAL}.max
        return false if now - @last_ping < interval
        quiet = quiet_hosts(now)
        unless quiet.empty?
          Log.warn { "dead man's switch is holding its pings, #{quiet.join(", ")} stopped checking in" } unless quiet == @holding
          @holding = quiet
          return false
        end
        Log.info { "dead man's switch pinging again, all hosts are checking in" } unless @holding.empty?
        @holding = [] of String
        @last_ping = now
        ping
      end

      def reset! : Nil
        @last_ping = 0
        @holding = [] of String
      end

      def ping : Bool
        return false unless configured?
        ping(Settings.string("deadman.url"))
      end

      def ping(url : String) : Bool
        return false unless Webhook.valid_url?(url)
        uri = URI.parse(url.strip)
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

      def self.configured? : Bool
        Monitoring.services.dead_man.configured?
      end

      def self.start : Nil
        Monitoring.services.dead_man.start
      end

      def self.quiet_hosts(now : Int64 = Monitoring.now_unix) : Array(String)
        Monitoring.services.dead_man.quiet_hosts(now)
      end

      def self.healthy?(now : Int64 = Monitoring.now_unix) : Bool
        Monitoring.services.dead_man.healthy?(now)
      end

      def self.tick(now : Int64 = Monitoring.now_unix) : Bool
        Monitoring.services.dead_man.tick(now)
      end

      def self.reset! : Nil
        Monitoring.services.dead_man.reset!
      end

      def self.ping : Bool
        Monitoring.services.dead_man.ping
      end

      def self.ping(url : String) : Bool
        Monitoring.services.dead_man.ping(url)
      end
    end
  end
end
