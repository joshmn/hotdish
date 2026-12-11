require "json"
require "../../monitoring/bandwidth"

module Hotdish
  module Web
    module Presenters
      record BandwidthUsage, name : String, rx : Float64, tx : Float64, deleted : Bool = false

      record BandwidthView,
        today : Hotdish::Monitoring::Bandwidth::Totals,
        this_month : Hotdish::Monitoring::Bandwidth::Totals,
        last_month : Hotdish::Monitoring::Bandwidth::Totals,
        month : String,
        month_label : String,
        month_total : Hotdish::Monitoring::Bandwidth::Totals,
        months : Array({String, String}),
        days_json : String,
        usage : Array(BandwidthUsage)

      module BandwidthPresenter
        MONTH_FORMAT = "%Y-%m"

        def self.month_key(time : Time) : String
          time.to_s(MONTH_FORMAT)
        end

        def self.view(host_id : Int64, subject : String?, month : String?, now : Time = Time.utc) : BandwidthView
          bandwidth = Hotdish::Monitoring::Bandwidth
          unix = now.to_unix
          today = bandwidth.day_start(unix)
          current = bandwidth.month_start(now)
          previous = current.shift(months: -1)
          following = current.shift(months: 1)
          months = bandwidth.months(host_id, subject, now)
          selected = months.find { |candidate| month_key(candidate) == month } || current
          selected_end = selected.shift(months: 1)
          days = bandwidth.days(host_id, subject, selected.to_unix, selected_end.to_unix, unix)
          by_day = days.to_h { |day| {day.day, day} }
          rows = [] of {Int32, Float64?, Float64?}
          day = selected
          while day < selected_end
            entry = by_day[day.to_unix]?
            future = day.to_unix > today
            rows << {day.day, future ? nil : (entry.try(&.rx) || 0.0), future ? nil : (entry.try(&.tx) || 0.0)}
            day = day.shift(days: 1)
          end
          month_total = days.reduce(Hotdish::Monitoring::Bandwidth::Totals.zero) { |sum, entry| sum + Hotdish::Monitoring::Bandwidth::Totals.new(entry.rx, entry.tx) }
          usage = subject ? [] of BandwidthUsage : usage_rows(host_id, selected.to_unix, selected_end.to_unix, unix)
          BandwidthView.new(
            today: bandwidth.total(host_id, subject, today, today + Hotdish::Monitoring::Bandwidth::DAY, unix),
            this_month: bandwidth.total(host_id, subject, current.to_unix, following.to_unix, unix),
            last_month: bandwidth.total(host_id, subject, previous.to_unix, current.to_unix, unix),
            month: month_key(selected),
            month_label: selected.to_s("%B %Y"),
            month_total: month_total,
            months: months.map { |candidate| {month_key(candidate), candidate.to_s("%B %Y")} },
            days_json: rows.to_json,
            usage: usage
          )
        end

        def self.usage_rows(host_id : Int64, from : Int64, to : Int64, now : Int64) : Array(BandwidthUsage)
          rows = Hotdish::Monitoring::Bandwidth.by_subject(host_id, from, to, now)
          live = Hotdish.db.reader.query_all("SELECT name FROM vms", as: String).to_set
          rows.map do |row|
            name = row.subject.lchop("vm:")
            BandwidthUsage.new(name, row.rx, row.tx, !live.includes?(name))
          end
        end
      end
    end
  end
end
