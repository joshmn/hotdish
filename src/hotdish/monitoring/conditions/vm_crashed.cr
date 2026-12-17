module Hotdish
  module Monitoring
    module Conditions
      class VmCrashed < Condition
        WINDOW = 3600_i64

        def call(rule : Rule, now : Int64) : Findings
          findings = Findings.new
          Hotdish.db.reader.query_each(<<-SQL, now - WINDOW) do |rs|
            SELECT host_id, name, last_crash_at, last_crash_kind FROM vms WHERE last_crash_at IS NOT NULL AND last_crash_at >= ?
            SQL
            host_id = rs.read(Int64)
            name = rs.read(String)
            at = rs.read(Int64)
            kind = rs.read(String?) || "panic"
            findings.add("vm:#{name}", message(name, kind, at), host_id)
          end
          findings
        end

        private def message(name : String, kind : String, at : Int64) : String
          time = Time.unix(at).to_s("%Y-%m-%d %H:%M UTC")
          if kind == "watchdog"
            "#{name} stopped responding and its watchdog restarted it at #{time}"
          else
            "#{name} crashed and was restarted at #{time}"
          end
        end
      end
    end
  end
end
