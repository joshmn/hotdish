module Hotdish
  module Realtime
    module Fallback
      WINDOW           = 10.seconds
      SSH_FAILURE_CODE = 255

      ERROR_PATTERNS = [
        /\Assh: connect to host .+ port \d+: .+/i,
        /\Assh: could not resolve hostname/i,
        /\Assh_exchange_identification/i,
        /\Akex_exchange_identification/i,
        /\Aconnection (timed out|refused|reset|closed)/i,
        /\Aconnect(ion)? to .+ (timed out|refused|closed)/i,
        /\Ano route to host/i,
        /\Anetwork is unreachable/i,
        /\Apermission denied/i,
        /\Ahost key verification failed/i,
        /\Aoperation timed out/i,
        /\Aread from remote host .+/i,
        /\Awarning: permanently added/i,
      ]

      ANSI = /\e\[[0-9;?]*[ -\/]*[@-~]|\e[()][0-9A-B]|\e[=>]/

      def self.decide(exit_code : Int32?, elapsed : Time::Span, output : String, window : Time::Span = WINDOW) : String?
        return if exit_code.nil? || exit_code == 0
        return if elapsed >= window
        lines = output.gsub(ANSI, "").split(/[\r\n]+/).map(&.strip).reject(&.empty?)
        return "ssh exited with code #{exit_code}" if lines.empty?
        informative = lines.select { |line| ERROR_PATTERNS.any?(&.matches?(line)) && !line.matches?(/\Awarning:/i) }
        if exit_code == SSH_FAILURE_CODE
          return truncate(informative.first? || "ssh exited with code #{exit_code}")
        end
        return unless lines.all? { |line| ERROR_PATTERNS.any?(&.matches?(line)) }
        truncate(informative.first? || "ssh exited with code #{exit_code}")
      end

      private def self.truncate(line : String) : String
        line.size > 200 ? line[0, 200] : line
      end
    end
  end
end
