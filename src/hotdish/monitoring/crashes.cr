require "./monitoring"

module Hotdish
  module Monitoring
    module Crashes
      RULE   = "vm_crashed"
      WINDOW = 3600_i64

      def self.observe(host_id : Int64, domains : Array(HostTypes::DomainStats)) : Nil
        domains.each do |domain|
          at = domain.crash_at || next
          kind = domain.crash_kind == "watchdog" ? "watchdog" : "panic"
          changed = Hotdish.db.writer.exec(<<-SQL, at, kind, host_id, domain.name, at).rows_affected
            UPDATE vms SET last_crash_at = ?, last_crash_kind = ?
            WHERE host_id = ? AND name = ? AND (last_crash_at IS NULL OR last_crash_at < ?)
            SQL
          Log.warn { "#{domain.name} #{kind == "watchdog" ? "was restarted by its watchdog" : "crashed and was restarted"}" } if changed > 0
        end
      end

      def self.message(name : String, kind : String, at : Int64) : String
        time = Time.unix(at).to_s("%Y-%m-%d %H:%M UTC")
        if kind == "watchdog"
          "#{name} stopped responding and its watchdog restarted it at #{time}"
        else
          "#{name} crashed and was restarted at #{time}"
        end
      end

      def self.findings(now : Int64) : Engine::Findings
        findings = Engine::Findings.new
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
    end
  end
end
