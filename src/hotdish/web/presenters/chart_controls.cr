require "./records"
require "./vm_presenter"
require "./bandwidth_presenter"

module Hotdish
  module Web
    module Presenters
      record ChartControls,
        main : Hash(String, String),
        more : Hash(String, String),
        more_label : String?,
        exports : Array(ChartSpec),
        detail_exports : Bool,
        month : String? do
        def self.build(range : String, charts : Array(ChartSpec), bandwidth : BandwidthView?, now : Time = Time.utc) : self
          main = {"1h" => "1 hour", "6h" => "6 hours", "24h" => "24 hours", "7d" => "7 days", "30d" => "30 days"}
          more = VMPresenter::PERIODS.reject { |key, _| main.has_key?(key) || key == "custom" }
          month = bandwidth.try(&.month)
          month = nil if month == BandwidthPresenter.month_key(now)
          new(main, more, more[range]?, charts.reject(&.detail), charts.any?(&.detail), month)
        end
      end
    end
  end
end
