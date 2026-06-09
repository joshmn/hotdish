require "http/client"
require "socket"
require "./monitoring"

module Hotdish
  module Monitoring
    record Check,
      id : Int64,
      vm_id : Int64,
      vm_name : String,
      host_id : Int64,
      kind : String,
      target : String,
      expected_status : Int32?,
      interval_seconds : Int32,
      enabled : Bool,
      last_ok : Int64?,
      last_error : String?,
      last_checked_at : Int64?,
      consecutive_failures : Int32 do
      include JSON::Serializable

      COLUMNS = <<-SQL
        c.id, c.vm_id, v.name, v.host_id, c.kind, c.target, c.expected_status, c.interval_seconds, c.enabled,
        c.last_ok, c.last_error, c.last_checked_at, c.consecutive_failures
        SQL

      def self.from_rs(rs : DB::ResultSet) : Check
        new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int32?), rs.read(Int32),
          rs.read(Int64) == 1, rs.read(Int64?), rs.read(String?), rs.read(Int64?), rs.read(Int32))
      end

      def due?(now : Int64) : Bool
        enabled && (last_checked_at.nil? || now - last_checked_at.not_nil! >= interval_seconds)
      end

      def state : String
        if last_checked_at.nil?
          "pending"
        elsif consecutive_failures > 0
          "failing"
        else
          "ok"
        end
      end
    end

    record CheckResult, ok : Bool, error : String?

    module Checks
      KINDS        = %w(http tcp)
      MIN_INTERVAL =    10
      MAX_INTERVAL = 86400

      @@running = Set(Int64).new

      class_property http_timeout : Time::Span = 10.seconds
      class_property tcp_timeout : Time::Span = 5.seconds

      def self.run_loops : Nil
        Runtime.every(5.seconds, "monitoring-checks") { run_due }
      end

      def self.all : Array(Check)
        Hotdish.db.reader.query_all("SELECT #{Check::COLUMNS} FROM checks c JOIN vms v ON v.id = c.vm_id ORDER BY v.name, c.id") { |rs| Check.from_rs(rs) }
      end

      def self.find(id : Int64) : Check?
        Hotdish.db.reader.query_one?("SELECT #{Check::COLUMNS} FROM checks c JOIN vms v ON v.id = c.vm_id WHERE c.id = ?", id) { |rs| Check.from_rs(rs) }
      end

      def self.local_host_ids : Set(Int64)
        Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE kind = 'local'", as: Int64).to_set
      end

      def self.due(now : Int64 = Monitoring.now_unix) : Array(Check)
        local = local_host_ids
        all.select { |check| check.due?(now) && local.includes?(check.host_id) && !@@running.includes?(check.id) }
      end

      def self.run_due(now : Int64 = Monitoring.now_unix) : Int32
        checks = due(now)
        checks.each do |check|
          @@running << check.id
          spawn(name: "monitoring-check-#{check.id}") do
            begin
              run_check(check)
            rescue error
              Log.warn(exception: error) { "check #{check.id} couldn't run" }
            ensure
              @@running.delete(check.id)
            end
          end
        end
        checks.size
      end

      def self.run_check(check : Check, now : Int64 = Monitoring.now_unix) : CheckResult
        result = probe(check)
        if result.ok
          Hotdish.db.writer.exec("UPDATE checks SET last_ok = ?, last_checked_at = ?, last_error = NULL, consecutive_failures = 0 WHERE id = ?", now, now, check.id)
        else
          Hotdish.db.writer.exec("UPDATE checks SET last_checked_at = ?, last_error = ?, consecutive_failures = consecutive_failures + 1 WHERE id = ?", now, result.error, check.id)
        end
        result
      end

      def self.probe(check : Check) : CheckResult
        probe(check.kind, check.target, check.expected_status)
      end

      def self.probe(kind : String, target : String, expected_status : Int32? = nil) : CheckResult
        case kind
        when "http" then probe_http(target, expected_status || 200)
        when "tcp"  then probe_tcp(target)
        else             CheckResult.new(false, "unknown check type #{kind}")
        end
      end

      def self.probe_http(target : String, expected : Int32) : CheckResult
        outcome = Monitoring.with_timeout(http_timeout + 2.seconds) do
          begin
            uri = URI.parse(target)
            client = HTTP::Client.new(uri)
            client.connect_timeout = http_timeout
            client.read_timeout = http_timeout
            client.write_timeout = http_timeout
            begin
              response = client.get(uri.request_target)
              if response.status_code == expected
                CheckResult.new(true, nil)
              else
                CheckResult.new(false, "got HTTP #{response.status_code}, expected #{expected}")
              end
            ensure
              client.close
            end
          rescue error
            CheckResult.new(false, error.message || error.class.name)
          end
        end
        outcome || CheckResult.new(false, "no response after #{http_timeout.total_seconds.to_i}s")
      end

      def self.probe_tcp(target : String) : CheckResult
        host, port = split_host_port(target)
        return CheckResult.new(false, "the target has to look like host:port") unless host && port
        outcome = Monitoring.with_timeout(tcp_timeout + 2.seconds) do
          begin
            TCPSocket.new(host, port, connect_timeout: tcp_timeout).close
            CheckResult.new(true, nil)
          rescue error
            CheckResult.new(false, error.message || error.class.name)
          end
        end
        outcome || CheckResult.new(false, "no response after #{tcp_timeout.total_seconds.to_i}s")
      end

      def self.split_host_port(target : String) : {String?, Int32?}
        text = target.strip
        index = text.rindex(':')
        return {nil, nil} unless index
        host = text[0, index].strip("[]")
        port = text[index + 1..].to_i?
        return {nil, nil} if host.empty? || port.nil? || port < 1 || port > 65535
        {host, port}
      end

      def self.validate(vm_id : Int64, kind : String, target : String, expected_status : Int32?, interval_seconds : Int32) : Nil
        raise ValidationError.new("pick a VM to check") unless Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE id = ?", vm_id, as: Int32)
        raise ValidationError.new("the check type has to be http or tcp") unless KINDS.includes?(kind)
        raise ValidationError.new("the interval has to be between #{MIN_INTERVAL} and #{MAX_INTERVAL} seconds") unless interval_seconds.in?(MIN_INTERVAL..MAX_INTERVAL)
        if kind == "http"
          raise ValidationError.new("the URL has to start with http:// or https://") unless Webhook.valid_url?(target)
          raise ValidationError.new("the expected status has to be between 100 and 599") if expected_status && !expected_status.in?(100..599)
        else
          host, port = split_host_port(target)
          raise ValidationError.new("the target has to look like host:port, for example 10.0.0.5:22") unless host && port
        end
      end

      def self.create(vm_id : Int64, kind : String, target : String, expected_status : Int32?, interval_seconds : Int32, actor : Audit::Actor) : Check
        target = target.strip
        validate(vm_id, kind, target, expected_status, interval_seconds)
        expected = kind == "http" ? (expected_status || 200) : nil
        id = Hotdish.db.writer.exec("INSERT INTO checks (vm_id, kind, target, expected_status, interval_seconds) VALUES (?, ?, ?, ?, ?)", vm_id, kind, target, expected, interval_seconds).last_insert_id
        Audit.record("check.create", actor, target: "check:#{id}", details: {"kind" => kind, "target" => target})
        find(id).not_nil!
      end

      def self.update(id : Int64, vm_id : Int64, kind : String, target : String, expected_status : Int32?, interval_seconds : Int32, actor : Audit::Actor) : Check
        raise ValidationError.new("that check doesn't exist") unless find(id)
        target = target.strip
        validate(vm_id, kind, target, expected_status, interval_seconds)
        expected = kind == "http" ? (expected_status || 200) : nil
        Hotdish.db.writer.exec(<<-SQL, vm_id, kind, target, expected, interval_seconds, id)
          UPDATE checks SET vm_id = ?, kind = ?, target = ?, expected_status = ?, interval_seconds = ?,
            last_checked_at = NULL, last_error = NULL, consecutive_failures = 0 WHERE id = ?
          SQL
        Audit.record("check.update", actor, target: "check:#{id}", details: {"kind" => kind, "target" => target})
        find(id).not_nil!
      end

      def self.set_enabled(id : Int64, enabled : Bool, actor : Audit::Actor) : Bool
        changed = Hotdish.db.writer.exec("UPDATE checks SET enabled = ?, consecutive_failures = 0 WHERE id = ?", enabled ? 1 : 0, id).rows_affected > 0
        Audit.record("check.#{enabled ? "enable" : "disable"}", actor, target: "check:#{id}") if changed
        changed
      end

      def self.delete(id : Int64, actor : Audit::Actor) : Bool
        changed = Hotdish.db.writer.exec("DELETE FROM checks WHERE id = ?", id).rows_affected > 0
        Audit.record("check.delete", actor, target: "check:#{id}") if changed
        changed
      end
    end
  end
end
