module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Charts
          def series(vm : Hotdish::VMs::VM, metrics : Array(String), span : Time::Span) : Array(Float64)
            merged = Hash(Int64, Float64).new(0.0)
            metrics.each do |metric|
              Monitoring.history(vm.host_id, "vm:#{vm.name}", metric, span).each { |(ts, value)| merged[ts] += value }
            end
            merged.keys.sort.map { |ts| merged[ts] }
          end

          def sparks(vm : Hotdish::VMs::VM) : Array(Spark)
            hour = 1.hour
            [
              Spark.new("cpu", "CPU", "percent", series(vm, ["cpu"], hour)),
              Spark.new("mem", "Memory", "percent", series(vm, ["mem"], hour)),
              Spark.new("disk", "Disk I/O", "rate", series(vm, ["disk_read", "disk_write"], hour)),
              Spark.new("net", "Network", "rate", series(vm, ["net_rx", "net_tx"], hour)),
            ]
          end

          def period_params(range : String, from : Int64? = nil, to : Int64? = nil) : Hash(String, String)
            if range == Hotdish::Monitoring::Period::CUSTOM && from && to
              {"from" => from.to_s, "to" => to.to_s}
            else
              {"range" => range}
            end
          end

          def resolve_period(range : String, from : String?, to : String?, now : Int64 = Time.utc.to_unix) : {String, Int64?, Int64?, String?}
            period, error = Hotdish::Monitoring::Period.resolve(range, from, to, now)
            return {period.key, period.from, period.to, nil} if period.custom?
            {period.key, nil, nil, error.try { |message| VMPresenter.sentence(message) }}
          end

          def chart_url(vm : Hotdish::VMs::VM, metric : String, range : String, from : Int64? = nil, to : Int64? = nil) : String
            query = HTTP::Params.encode({"host_id" => vm.host_id.to_s, "subject" => "vm:#{vm.name}", "metric" => metric}.merge(period_params(range, from, to)))
            "/api/v1/metrics?#{query}"
          end

          def charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
            CHARTS.map do |(title, unit, lines)|
              entries = lines.map { |(label, metric)| {url: chart_url(vm, metric, range, from, to), label: label, metric: metric} }
              capacity, capacity_unit = chart_capacity(lines.first[1], vm.vcpus, "vCPU", vm.ram_mb * 1_048_576_i64)
              ChartSpec.new(title, unit, entries.to_json, capacity: capacity, capacity_unit: capacity_unit)
            end
          end

          def chart_capacity(metric : String, cpus : Int32?, cpu_unit : String, memory_bytes : Int64?) : Tuple(Float64?, String)
            case metric
            when "cpu" then cpus && cpus > 0 ? {cpus.to_f, cpu_unit} : {nil, ""}
            when "mem" then memory_bytes && memory_bytes > 0 ? {memory_bytes.to_f, "bytes"} : {nil, ""}
            else            {nil, ""}
            end
          end

          def overview_charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
            OVERVIEW_CHARTS.map do |(title, unit, lines)|
              entries = lines.map { |(label, metric)| {url: chart_url(vm, metric, range, from, to), label: label, metric: metric} }
              ChartSpec.new(title, unit, entries.to_json)
            end
          end
        end
      end
    end
  end
end
