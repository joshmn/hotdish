require "kemal"
require "csv"
require "json"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Audit
        extend Helpers

        PER_PAGE    =   50
        EXPORT_PAGE = 1000
        MAX_API     = 5000

        record Filter, actor : String = "", action : String = "", target : String = "", from : String = "", to : String = "", ip : String = "" do
          def self.from_params(params : Hash(String, String)) : Filter
            new(
              params["actor"]?.try(&.strip) || "",
              params["action"]?.try(&.strip) || "",
              params["target"]?.try(&.strip) || "",
              params["from"]?.try(&.strip) || "",
              params["to"]?.try(&.strip) || "",
              params["ip"]?.try(&.strip) || ""
            )
          end

          def to_query(extra : Hash(String, String) = {} of String => String) : String
            pairs = {"actor" => actor, "action" => action, "target" => target, "ip" => ip, "from" => from, "to" => to}.merge(extra).reject { |_, value| value.empty? }
            URI::Params.encode(pairs)
          end

          def from_time : Time?
            parse_day(from)
          end

          def to_time : Time?
            parse_day(to).try { |day| day + 1.day }
          end

          def errors : Array(String)
            problems = [] of String
            problems << "From isn't a date. Use YYYY-MM-DD." if !from.empty? && from_time.nil?
            problems << "To isn't a date. Use YYYY-MM-DD." if !to.empty? && to_time.nil?
            problems
          end

          def conditions(since : Time? = nil, before_id : Int64? = nil) : {String, Array(DB::Any)}
            clauses = [] of String
            args = [] of DB::Any
            {"actor" => actor, "action" => action, "target" => target}.each do |column, value|
              next if value.empty?
              clauses << "#{column} LIKE ? ESCAPE '\\'"
              args << "%#{Filter.like_escape(value)}%"
            end
            unless ip.empty?
              if ip.ends_with?('*')
                clauses << "source_ip LIKE ? ESCAPE '\\'"
                args << "#{Filter.like_escape(ip.rchop('*'))}%"
              else
                clauses << "source_ip = ?"
                args << ip
              end
            end
            if lower = since || from_time
              clauses << "ts >= ?"
              args << lower.to_unix
            end
            if upper = to_time
              clauses << "ts < ?"
              args << upper.to_unix
            end
            if before_id
              clauses << "id < ?"
              args << before_id
            end
            {clauses.empty? ? "" : "WHERE " + clauses.join(" AND "), args}
          end

          def self.like_escape(value : String) : String
            value.gsub('\\', "\\\\").gsub('%', "\\%").gsub('_', "\\_")
          end

          private def parse_day(value : String) : Time?
            return if value.empty?
            Time.parse(value, "%F", Time::Location.local)
          rescue Time::Format::Error | ArgumentError
            nil
          end
        end

        COLUMNS = "id, ts, actor, token_name, source_ip, action, target, details, result, prev_hash, hash"

        def self.read(rs : DB::ResultSet) : Hotdish::Audit::Entry
          Hotdish::Audit::Entry.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String?), rs.read(String?), rs.read(String), rs.read(String?), rs.read(String), rs.read(String), rs.read(String), rs.read(String))
        end

        def self.count(filter : Filter, since : Time? = nil) : Int64
          where, args = filter.conditions(since)
          Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log #{where}", args: args, as: Int64)
        end

        def self.entries(filter : Filter, limit : Int32, offset : Int32 = 0, since : Time? = nil, before_id : Int64? = nil, ascending : Bool = false) : Array(Hotdish::Audit::Entry)
          where, args = filter.conditions(since, before_id)
          args << limit.to_i64
          args << offset.to_i64
          order = ascending ? "ASC" : "DESC"
          Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM audit_log #{where} ORDER BY id #{order} LIMIT ? OFFSET ?", args: args) { |row| read(row) }
        end

        MAX_SINCE_SECONDS = 3650_i64 * 86400

        def self.parse_since(value : String?, now : Time = Time.utc) : Time?
          return if value.nil? || value.empty?
          match = value.match(/\A(\d+)([smhdw])\z/)
          return unless match
          amount = match[1].to_i64?
          return unless amount
          unit = case match[2]
                 when "s" then 1_i64
                 when "m" then 60_i64
                 when "h" then 3600_i64
                 when "d" then 86400_i64
                 else          604800_i64
                 end
          return if amount > MAX_SINCE_SECONDS // unit
          now - (amount * unit).seconds
        end

        def self.csv_cell(value : String?) : String
          text = value || ""
          text.starts_with?('=') || text.starts_with?('+') || text.starts_with?('-') || text.starts_with?('@') || text.starts_with?('\t') || text.starts_with?('\r') ? "'" + text : text
        end

        def self.write_csv(io : IO, filter : Filter) : Nil
          CSV.build(io) do |csv|
            csv.row "id", "time", "actor", "token", "source_ip", "action", "target", "result", "details"
            cursor : Int64? = nil
            loop do
              batch = entries(filter, EXPORT_PAGE, before_id: cursor)
              break if batch.empty?
              batch.each do |entry|
                csv.row entry.id, Time.unix(entry.ts).to_rfc3339, csv_cell(entry.actor), csv_cell(entry.token_name), csv_cell(entry.source_ip), csv_cell(entry.action), csv_cell(entry.target), entry.result, csv_cell(entry.details)
              end
              cursor = batch.last.id
              break if batch.size < EXPORT_PAGE
            end
          end
        end

        def self.entry_json(entry : Hotdish::Audit::Entry)
          details = begin
            JSON.parse(entry.details)
          rescue JSON::ParseException
            JSON::Any.new(entry.details)
          end
          {id: entry.id, ts: entry.ts, actor: entry.actor, token_name: entry.token_name, source_ip: entry.source_ip, action: entry.action, target: entry.target, details: details, result: entry.result}
        end

        def self.pretty_details(raw : String) : String
          JSON.parse(raw).to_pretty_json
        rescue JSON::ParseException
          raw
        end

        def self.draw : Nil
          get "/audit" do |env|
            page(env)
          end

          get "/audit.csv" do |env|
            export(env)
          end

          post "/audit/verify" do |env|
            verify(env)
          end

          get "/api/v1/audit" do |env|
            api_index(env)
          end
        end

        def self.filter_from(env : HTTP::Server::Context) : Filter
          Filter.from_params(env.params.query.to_h)
        end

        def self.page(env : HTTP::Server::Context) : String
          title = "Audit log"
          nav = "audit"
          filter = filter_from(env)
          problems = filter.errors
          current_page = Math.max(1, env.params.query["page"]?.try(&.to_i?) || 1)
          total = problems.empty? ? count(filter) : 0_i64
          pages = Math.max(1, ((total + PER_PAGE - 1) // PER_PAGE).to_i)
          current_page = Math.min(current_page, pages)
          rows = problems.empty? ? entries(filter, PER_PAGE, (current_page - 1) * PER_PAGE) : [] of Hotdish::Audit::Entry
          render "src/views/audit/index.ecr", "src/views/layout.ecr"
        end

        def self.export(env : HTTP::Server::Context) : String?
          filter = filter_from(env)
          unless filter.errors.empty?
            env.response.status_code = 400
            env.response.content_type = "text/plain"
            return filter.errors.join(" ")
          end
          env.response.content_type = "text/csv; charset=utf-8"
          env.response.headers["Content-Disposition"] = %(attachment; filename="hotdish-audit-#{Time.utc.to_s("%Y%m%d")}.csv")
          write_csv(env.response, filter)
          nil
        end

        def self.verify(env : HTTP::Server::Context) : String?
          broken = Hotdish::Audit.verify
          total = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64)
          if broken
            redirect_with(env, "/audit", "error", "The audit chain breaks at entry #{broken}. A row was changed or removed.")
          else
            redirect_with(env, "/audit", "success", "The audit chain is intact. Checked #{total} #{total == 1 ? "entry" : "entries"}.")
          end
        end

        def self.api_index(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          raw = env.params.query["since"]?
          since = parse_since(raw)
          if raw && !raw.empty? && since.nil?
            env.response.status_code = 400
            return {error: "since needs a span like 30m, 24h, 7d or 2w"}.to_json
          end
          limit = (env.params.query["limit"]?.try(&.to_i?) || 500).clamp(1, MAX_API)
          filter = filter_from(env)
          unless filter.errors.empty?
            env.response.status_code = 400
            return {error: filter.errors.join(" ")}.to_json
          end
          {entries: entries(filter, limit, since: since).map { |entry| entry_json(entry) }}.to_json
        end
      end
    end
  end
end
