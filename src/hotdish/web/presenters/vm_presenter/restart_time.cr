module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class RestartTime
          def default_restart_at(now : Time = Time.local) : Int64
            at = Time.local(now.year, now.month, now.day, 3, 0, 0, location: now.location)
            at += 1.day if at <= now + 30.minutes
            at.to_unix
          end

          def datetime_value(unix : Int64) : String
            Time.unix(unix).to_local.to_s(DATETIME_FORMAT)
          end

          def parse_datetime(text : String?) : Time
            value = text.try(&.strip).presence || raise Hotdish::VMs::ValidationError.new("pick a date and time")
            Time.parse(value, DATETIME_FORMAT, Time::Location.local)
          rescue Time::Format::Error
            raise Hotdish::VMs::ValidationError.new("#{text} isn't a date and time Hot Dish can read, try something like 2026-12-06T03:00")
          end
        end
      end
    end
  end
end
