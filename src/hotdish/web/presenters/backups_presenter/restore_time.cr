module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class RestoreTime
          def age_text(seconds : Int) : String
            total = {seconds.to_i64, 0_i64}.max
            return "under a minute" if total < 60
            return "#{total // 60} min" if total < 3600
            if total < 86_400
              hours, minutes = total // 3600, (total % 3600) // 60
              return minutes.zero? ? "#{hours} h" : "#{hours} h #{minutes} min"
            end
            days, hours = total // 86_400, (total % 86_400) // 3600
            hours.zero? ? "#{days} d" : "#{days} d #{hours} h"
          end

          def day_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
            moment = Time.unix(at).in(location)
            today = now.in(location)
            return "Today" if moment.to_s("%Y-%m-%d") == today.to_s("%Y-%m-%d")
            return "Yesterday" if moment.to_s("%Y-%m-%d") == today.shift(days: -1).to_s("%Y-%m-%d")
            moment.year == today.year ? moment.to_s("%b %-d") : moment.to_s("%b %-d, %Y")
          end

          def when_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
            day = day_label(at, now, location)
            day = day.downcase if day.in?("Today", "Yesterday")
            "#{day} #{Time.unix(at).in(location).to_s("%H:%M")}"
          end

          def time_label(at : Int64, location : Time::Location = Time::Location.local) : String
            Time.unix(at).in(location).to_s("%H:%M")
          end
        end
      end
    end
  end
end
