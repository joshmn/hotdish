require "../auth/identity"
require "../monitoring/monitoring"

module Hotdish
  module Web
    class PageContext
      property scripts : String = ""
      property styles : String = ""
      getter? pinned_metrics : Bool = false

      def custom_metrics(source : String, tab : String) : Nil
        @pinned_metrics = tab == "overview" && Monitoring::Custom.pinned?(source)
        return unless pinned_metrics? || tab.in?("monitoring", "charts", "custom")
        assets = %w[vendor/uplot/uPlot.iife.min.js js/charts.js js/chart_grid.js js/metric_charts.js js/custom_metrics.js]
        @scripts = (@scripts.split | assets).join(" ")
        @styles = "vendor/uplot/uPlot.min.css"
      end
    end
  end
end

class HTTP::Server::Context
  property reporting_key : Hotdish::Monitoring::Custom::Key? = nil
  property json_bytes : Int64 = 0_i64
  property current_user : Hotdish::Auth::Identity? = nil
  property flash_messages : Array({String, String})? = nil
  getter page : Hotdish::Web::PageContext = Hotdish::Web::PageContext.new
  property form_document : HTTP::Params? = nil
  property json_document : Hash(String, JSON::Any)? = nil
end
