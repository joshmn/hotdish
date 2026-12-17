module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Charts
          def temperature_chips(sensors : Array(HostTypes::Temperature)) : Array(ChipTemps)
            sensors.group_by { |sensor| sensor.chip.presence || sensor.label.partition(' ')[0] }.map do |chip, group|
              rows = group.map { |sensor| {sensor.label.starts_with?("#{chip} ") ? sensor.label.lchop("#{chip} ") : sensor.label, sensor.celsius} }
              ChipTemps.new(chip, rows, group.max_of(&.celsius))
            end
          end

          def charts(host_id : Int64, range : String, from : Int64? = nil, to : Int64? = nil, stats : HostTypes::HostStats? = nil) : Array(ChartSpec)
            specs = CHARTS.map do |(title, unit, lines)|
              entries = lines.map { |(label, metric)| series_entry(host_id, metric, label, range, from, to) }
              capacity, capacity_unit = VMPresenter.chart_capacity(lines.first[1], stats.try(&.cpu_count), "threads", stats.try { |current| current.memory_total_kb * 1024 })
              ChartSpec.new(title, unit, entries.to_json, capacity: capacity, capacity_unit: capacity_unit)
            end
            specs.concat(temperature_charts(host_id, range, from, to))
            specs
          end

          def temperature_charts(host_id : Int64, range : String, from : Int64?, to : Int64?) : Array(ChartSpec)
            metrics = Hotdish::Monitoring.temperature_metrics(host_id)
            hottest = metrics.select(&.starts_with?("temphot:"))
            sensors = metrics.select(&.starts_with?("temp:"))
            specs = [] of ChartSpec
            return specs if hottest.empty? && sensors.empty?
            headline = hottest.empty? ? sensors : hottest
            entries = headline.map { |metric| series_entry(host_id, metric, metric.partition(":")[2], range, from, to) }
            specs << ChartSpec.new(hottest.empty? ? "Temperature" : "Temperature, hottest sensor on each chip", "celsius", entries.to_json)
            return specs if hottest.empty?
            chips = hottest.map(&.partition(":")[2]).sort_by { |chip| -chip.size }
            sensors.group_by { |metric| chips.find { |chip| metric.partition(":")[2].starts_with?("#{chip} ") } || metric.partition(":")[2].partition(" ")[0] }.to_a.sort_by(&.[0]).each do |chip, group|
              next if group.size < 2
              lines = group.map { |metric| series_entry(host_id, metric, metric.partition(":")[2].lchop("#{chip} "), range, from, to) }
              specs << ChartSpec.new("#{chip}, every sensor", "celsius", lines.to_json, true)
            end
            specs
          end

          def series_entry(host_id : Int64, metric : String, label : String, range : String, from : Int64?, to : Int64?) : NamedTuple(url: String, label: String, metric: String)
            query = HTTP::Params.encode({"host_id" => host_id.to_s, "subject" => "host", "metric" => metric}.merge(VMPresenter.period_params(range, from, to)))
            {url: "/api/v1/metrics?#{query}", label: label, metric: metric}
          end
        end
      end
    end
  end
end
