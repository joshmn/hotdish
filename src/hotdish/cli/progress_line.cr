require "json"
require "./size"

module Hotdish
  module CLI
    module ProgressLine
      BAR_WIDTH = 20

      def self.render(phase : String, percent : Float64?, rate : Int64?, eta_seconds : Int64?, width : Int32 = BAR_WIDTH) : String
        clamped = percent.try(&.clamp(0.0, 100.0))
        filled = clamped ? (clamped / 100.0 * width).floor.to_i : 0
        bar = "#" * filled + " " * (width - filled)
        shown = clamped ? clamped.round.to_i.to_s : "--"
        line = String.build do |io|
          io << phase << "  " << shown.rjust(3) << "%  [" << bar << "]"
          io << "  " << Size.format_rate(rate) if rate && rate > 0
          io << "  eta " << Size.format_duration(eta_seconds) if eta_seconds && eta_seconds >= 0
        end
        line
      end

      def self.from_event(data : JSON::Any) : String?
        phase = data["phase"]?.try(&.as_s?) || return
        percent = data["percent"]?.try { |value| value.as_f? || value.as_i64?.try(&.to_f) }
        rate = data["rate"]?.try(&.as_i64?)
        eta = data["eta_seconds"]?.try(&.as_i64?)
        render(phase, percent, rate, eta)
      end
    end
  end
end
