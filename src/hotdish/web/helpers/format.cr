module Hotdish
  module Web
    module Helpers
      module Format
        def bytes(value : Int | Float | Nil) : String
          value ? ByteSize.new(value).compact : "-"
        end

        def bytes_pair(part : Int | Float, whole : Int | Float) : String
          left = bytes(part)
          right = bytes(whole)
          number, _, unit = left.partition(' ')
          right.ends_with?(" #{unit}") ? "#{number} of #{right}" : "#{left} of #{right}"
        end

        def since_words(unix : Int64 | Int32 | Nil, now : Int64 = Time.utc.to_unix) : String
          return "ever" unless unix
          delta = (now - unix.to_i64).clamp(0_i64, Int64::MAX)
          count, unit = if delta < 60
                          {delta, "second"}
                        elsif delta < 3600
                          {delta // 60, "minute"}
                        elsif delta < 86400
                          {delta // 3600, "hour"}
                        else
                          {delta // 86400, "day"}
                        end
          "#{count} #{count == 1 ? unit : "#{unit}s"}"
        end

        def rate(value : Int | Float | Nil) : String
          value ? "#{bytes(value)}/s" : "-"
        end

        def percent(value : Float | Int | Nil) : String
          value ? "#{value.to_f.round(:ties_away).to_i}%" : "-"
        end

        def time_ago(unix : Int64 | Int32 | Nil) : String
          return "never" unless unix
          delta = Time.utc.to_unix - unix.to_i64
          future = delta < 0
          delta = delta.abs
          text = if delta < 60
                   "#{delta} s"
                 elsif delta < 3600
                   "#{delta // 60} min"
                 elsif delta < 86400
                   "#{delta // 3600} h"
                 else
                   days = delta // 86400
                   days == 1 ? "1 day" : "#{days} days"
                 end
          future ? "in #{text}" : "#{text} ago"
        end

        def timestamp(unix : Int64 | Int32 | Nil) : String
          return "-" unless unix
          Time.unix(unix.to_i64).to_local.to_s("%b %-d, %Y %l:%M %P").gsub("  ", " ")
        end

        def duration(seconds : Int | Float | Nil) : String
          seconds ? DurationText.new(seconds).spaced : "-"
        end
      end
    end
  end
end
