module Hotdish
  module Web
    module Presenters
      record TerminalPage, idle_minutes : Int32, retention_days : Int32 do
        def self.load : TerminalPage
          new(Settings.int("terminal.idle_minutes"), Settings.int("terminal.recording_retention_days"))
        end

        def kept_until(started_at : Int64) : Int64
          started_at + retention_days.to_i64 * 86400
        end
      end
    end
  end
end
