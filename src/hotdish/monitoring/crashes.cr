require "./monitoring"

module Hotdish
  module Monitoring
    module Crashes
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
    end
  end
end
