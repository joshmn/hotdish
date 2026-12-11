require "./upcoming"

module Hotdish
  module Web
    module Presenters
      record UpcomingPage, rows : Array(Row), zone : String, limit : Int32 do
        record Row, item : Upcoming::Item, time : String, group : String?

        def self.build(items : Array(Upcoming::Item), now : Time = Time.local) : self
          grouped = Upcoming.grouped?(items)
          previous = nil.as(String?)
          rows = items.map do |item|
            label = Upcoming.hour_label(item.at, now)
            group = grouped && label != previous ? label : nil
            previous = label
            Row.new(item, Upcoming.time_label(item.at, now), group)
          end
          new(rows, Upcoming.zone_label(now), Hotdish::Jobs::Slots.limit)
        end
      end
    end
  end
end
