require "./lines"

module Hotdish
  module Jobs
    class Cancelled < Exception
      def initialize
        super("job cancelled")
      end
    end

    record Progress,
      phase : String,
      percent : Float64? = nil,
      bytes_done : Int64? = nil,
      bytes_total : Int64? = nil,
      rate : Int64? = nil,
      eta_seconds : Int64? = nil do
      include JSON::Serializable
    end

    abstract class Reporter
      abstract def log(line : String) : Nil
      abstract def progress(progress : Progress) : Nil
      abstract def cancelled? : Bool

      def relay(line : Line) : Nil
        log(line.text)
      end

      def phase(name : String) : Nil
        progress(Progress.new(name))
        log("#{name}")
      end

      def progress(phase : String, percent : Float64? = nil, bytes_done : Int64? = nil, bytes_total : Int64? = nil, rate : Int64? = nil) : Nil
        eta = if rate && rate > 0 && bytes_done && bytes_total && bytes_total > bytes_done
                ((bytes_total - bytes_done) // rate).to_i64
              end
        percent ||= (bytes_done * 100.0 / bytes_total).round(1) if bytes_done && bytes_total && bytes_total > 0
        progress(Progress.new(phase, percent, bytes_done, bytes_total, rate, eta))
      end

      def check_cancelled! : Nil
        raise Cancelled.new if cancelled?
      end
    end

    class MemoryReporter < Reporter
      getter lines = [] of String
      getter updates = [] of Progress
      property? cancelled : Bool = false

      def log(line : String) : Nil
        @lines << line
      end

      def progress(progress : Progress) : Nil
        @updates << progress
      end
    end
  end
end
