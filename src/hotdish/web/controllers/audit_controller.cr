require "../presenters/audit_entries"
require "csv"
require "json"
require "../controller"

module Hotdish
  module Web
    module Controllers
      class AuditController < Controller
        include Presenters::AuditEntries

        def self.routes : Nil
          get "/audit" do |env|
            AuditController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/audit.csv" do |env|
            AuditController.new(env).download
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/audit/verify" do |env|
            AuditController.new(env).verify_chain
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/audit" do |env|
            AuditController.new(env).api_list
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def index : String
          title = "Audit log"
          nav = "audit"
          filter = filter_from
          problems = filter.errors
          current_page = Math.max(1, request.query_params["page"]?.try(&.to_i?) || 1)
          total = problems.empty? ? count(filter) : 0_i64
          pages = Math.max(1, ((total + PER_PAGE - 1) // PER_PAGE).to_i)
          current_page = Math.min(current_page, pages)
          rows = problems.empty? ? entries(filter, PER_PAGE, (current_page - 1) * PER_PAGE) : [] of Hotdish::Audit::Entry
          env = context
          render "src/views/audit/index.ecr", "src/views/layout.ecr"
        end

        def download : String?
          filter = filter_from
          unless filter.errors.empty?
            context.response.status_code = 400
            context.response.content_type = "text/plain"
            return filter.errors.join(" ")
          end
          context.response.content_type = "text/csv; charset=utf-8"
          context.response.headers["Content-Disposition"] = %(attachment; filename="hotdish-audit-#{Time.utc.to_s("%Y%m%d")}.csv")
          write_csv(context.response, filter)
          nil
        end

        def verify_chain : String?
          broken = Hotdish::Audit.verify
          total = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64)
          if broken
            redirect_with(context, "/audit", "error", "The audit chain breaks at entry #{broken}. A row was changed or removed.")
          else
            redirect_with(context, "/audit", "success", "The audit chain is intact. Checked #{total} #{total == 1 ? "entry" : "entries"}.")
          end
        end

        def api_list : String
          context.response.content_type = "application/json"
          raw = request.query_params["since"]?
          since = parse_since(raw)
          if raw && !raw.empty? && since.nil?
            context.response.status_code = 400
            return {error: "since needs a span like 30m, 24h, 7d or 2w"}.to_json
          end
          limit = (request.query_params["limit"]?.try(&.to_i?) || 500).clamp(1, MAX_API)
          filter = filter_from
          unless filter.errors.empty?
            context.response.status_code = 400
            return {error: filter.errors.join(" ")}.to_json
          end
          {entries: entries(filter, limit, since: since).map { |entry| entry_json(entry) }}.to_json
        end

        private def filter_from : Filter
          Filter.from_params(request.query_params.to_h)
        end
      end
    end
  end
end
