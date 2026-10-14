require "uri"
require "../../auth/rate_limiter"

module Hotdish
  module Remote
    module Join
      module Endpoints
        TEXT        = "text/plain; charset=utf-8"
        SCRIPT      = "text/x-shellscript; charset=utf-8"
        BINARY      = "application/octet-stream"
        MAX_BODY    = 4096
        MAX_CLIENTS = 4096
        GONE        = "this join command doesn't work any more. It works once, and it stops working an hour after you make it. Make a new one on the panel's Hosts page\n"

        record Reply, status : Int32, body : String = "", content_type : String = TEXT, file : String? = nil, bytes : Bytes? = nil do
          def size : Int64
            if path = file
              File.size(path).to_i64
            elsif data = bytes
              data.size.to_i64
            else
              body.bytesize.to_i64
            end
          end

          def write_body(io : IO) : Nil
            if path = file
              File.open(path) { |source| IO.copy(source, io) }
            elsif data = bytes
              io.write(data)
            else
              io << body
            end
          end
        end

        class_property rate : Float64 = 0.5
        class_property burst : Float64 = 30.0
        @@limiters = {} of String => Auth::RateLimiter
        @@lock = Mutex.new

        def self.join_path?(path : String) : Bool
          path.starts_with?("/join/")
        end

        def self.allow?(ip : String) : Bool
          limiter = @@lock.synchronize do
            @@limiters.clear if @@limiters.size >= MAX_CLIENTS
            @@limiters[ip] ||= Auth::RateLimiter.new(rate, burst)
          end
          limiter.take?
        end

        def self.reset : Nil
          @@lock.synchronize { @@limiters.clear }
        end

        def self.handle(method : String, path : String, query : String?, body : String?, ip : String) : Reply
          return Reply.new(429, "too many requests from #{ip}, wait a minute and try again\n") unless allow?(ip)
          token, _, action = path.lchop("/join/").partition('/')
          row = Join.lookup(token)
          unless row
            audit("host.join_refused", ip, nil, {"reason" => "unknown token", "action" => action.presence || "script"})
            return Reply.new(404, GONE)
          end
          form = URI::Params.parse(body || "")
          params = URI::Params.parse(query || "")
          case {method, action}
          when {"GET", ""}               then script(row, token, ip)
          when {"POST", "start"}         then start(row, form, ip)
          when {"GET", "binary"}         then binary(row, params["arch"]? || "", ip)
          when {"GET", "deploy.tar"}     then deploy(row, ip)
          when {"POST", "tailscale-key"} then tailscale_key(row, ip)
          when {"POST", "progress"}      then progress(row, form["step"]? || "")
          when {"GET", "status"}         then status(row)
          else
            Reply.new(404, "not found\n")
          end
        rescue error : Join::Error
          Reply.new(409, "#{error.message}\n")
        end

        def self.refuse(row : Row, ip : String, action : String) : Reply?
          return nil if Join.usable?(row)
          audit("host.join_refused", ip, row, {"reason" => row.expired? ? "expired" : "used", "action" => action})
          Reply.new(410, GONE)
        end

        def self.script(row : Row, token : String, ip : String) : Reply
          refuse(row, ip, "script").try { |reply| return reply }
          body = Script.render(Script.settings(row, token))
          audit("host.join_script", ip, row)
          Reply.new(200, body, SCRIPT)
        rescue error : Artifacts::Unavailable
          Reply.new(503, "echo #{Process.quote_posix("hotdish: the panel can't hand out Hot Dish right now: #{error.message}")} >&2; exit 1\n", SCRIPT)
        end

        def self.start(row : Row, form : URI::Params, ip : String) : Reply
          refuse(row, ip, "start").try { |reply| return reply }
          started = Join.start(row, form["hostname"]? || "", form["arch"]? || "", form["tailscale"]? == "1", ip)
          Reply.new(200, "name=#{started.name}\narch=#{started.arch}\nsha256=#{started.binary_sha}\n")
        end

        def self.binary(row : Row, arch : String, ip : String) : Reply
          refuse(row, ip, "binary").try { |reply| return reply }
          return Reply.new(409, "run the whole command from the panel, this part comes after the start\n") unless row.running?
          path = begin
            Artifacts.binary_path(arch)
          rescue error : Artifacts::Unavailable
            return Reply.new(409, "#{Join.other_arch_message(arch, error.message)}\n")
          end
          audit("host.join_binary", ip, row, {"arch" => arch})
          Reply.new(200, content_type: BINARY, file: path)
        end

        def self.deploy(row : Row, ip : String) : Reply
          refuse(row, ip, "deploy").try { |reply| return reply }
          return Reply.new(409, "run the whole command from the panel, this part comes after the start\n") unless row.running?
          audit("host.join_deploy", ip, row)
          Reply.new(200, content_type: "application/x-tar", bytes: Artifacts.deploy_tar)
        end

        def self.tailscale_key(row : Row, ip : String) : Reply
          refuse(row, ip, "tailscale-key").try { |reply| return reply }
          return Reply.new(409, "this command was made without Tailscale\n") unless row.tailscale
          Reply.new(200, "#{Join.tailscale_key(row, ip)}\n")
        end

        def self.progress(row : Row, step : String) : Reply
          return Reply.new(410, GONE) unless row.running? && !stale?(row)
          Join.progress(row, step)
          Reply.new(200, "ok\n")
        end

        def self.status(row : Row) : Reply
          return Reply.new(410, GONE) if stale?(row)
          Reply.new(200, "#{Join.status(row)}\n")
        end

        def self.stale?(row : Row, now : Int64 = Time.utc.to_unix) : Bool
          now - row.created_at > STATUS_GRACE.total_seconds
        end

        def self.audit(action : String, ip : String, row : Row?, details : Hash(String, String) = {} of String => String) : Nil
          Audit.record(action, Audit::Actor.new("join", source_ip: ip), target: row ? "join:#{row.id}" : "join", details: details, result: action == "host.join_refused" ? Audit::Result::Failed : Audit::Result::Ok)
        end
      end
    end
  end
end
