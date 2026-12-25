require "../../monitoring/host_health"

module Hotdish
  module Web
    module Presenters
      class HostHealthPage
        alias Health = Monitoring::HostHealth
        INTERVALS = Health::INTERVALS
        RANGES    = {"24h" => "24 hours", "7d" => "7 days", "30d" => "30 days", "90d" => "90 days"}

        getter current : Health::Report
        getter schedule : Health::Schedule
        getter range : String
        getter? issues : Bool
        getter page : Int32
        getter entries : Array(Health::Entry)
        getter? more : Bool
        getter trend : Array(Health::Point)
        getter since : Int64
        getter path : String
        getter last_id : Int64?

        def initialize(id : Int64, query : URI::Params)
          @path = HostPresenter.path(id, "health")
          @current = Health.current(id)
          @schedule = Health.schedule(id)
          @range = query["range"]? || "7d"
          @range = "7d" unless RANGES.has_key?(@range)
          @issues = query["issues"]? == "1"
          @page = Math.max(1, query["page"]?.try(&.to_i?) || 1)
          @since = Monitoring::Period.preset(@range, @current.checked_at).from
          @last_id = Health.last_id(id)
          @entries = Health.history(id, @since, @page, @issues)
          @more = @entries.size > Health::PAGE_SIZE
          @entries.pop if @more
          @trend = Health.trend(id, @since)
        end

        def link(range : String = @range, page : Int32 = 1, issues : Bool = @issues) : String
          "#{path}?range=#{range}&page=#{page}#{issues ? "&issues=1" : ""}#check-log"
        end

        def summary(report : Health::Report) : String
          problems = report.readings.select { |reading| reading.status.in?("failed", "warning", "unknown") }
          return "All reported checks passed" if problems.empty?
          problems.map { |reading| "#{reading.name} - #{reading.value}" }.join(", ")
        end
      end
    end
  end
end
