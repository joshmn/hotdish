require "./monitoring"

module Hotdish
  module Monitoring
    record Alert,
      id : Int64,
      rule_key : String,
      host_id : Int64?,
      subject : String,
      fingerprint : String,
      status : String,
      message : String,
      acknowledged_at : Int64?,
      acknowledged_by : String?,
      started_at : Int64,
      resolved_at : Int64?,
      last_notified_at : Int64? do
      include JSON::Serializable

      COLUMNS = "id, rule_key, host_id, subject, fingerprint, status, message, acknowledged_at, acknowledged_by, started_at, resolved_at, last_notified_at"

      def self.from_rs(rs : DB::ResultSet) : Alert
        new(rs.read(Int64), rs.read(String), rs.read(Int64?), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(Int64?), rs.read(String?), rs.read(Int64), rs.read(Int64?), rs.read(Int64?))
      end

      def firing? : Bool
        status == "firing"
      end

      def acknowledged? : Bool
        !acknowledged_at.nil?
      end
    end

    module Alerts
      def self.fingerprint(rule_key : String, subject : String) : String
        "#{rule_key}:#{subject}"
      end

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
        return unless Rules.enabled?(rule_key)
        now = Monitoring.now_unix
        print = fingerprint(rule_key, subject)
        created = Hotdish.db.transaction do |conn|
          existing = conn.query_one?("SELECT id, message FROM alerts WHERE fingerprint = ? AND status = 'firing'", print, as: {Int64, String})
          if existing
            conn.exec("UPDATE alerts SET message = ? WHERE id = ?", message, existing[0]) unless existing[1] == message
            nil
          else
            conn.exec(<<-SQL, rule_key, host_id, subject, print, message, now).last_insert_id
              INSERT INTO alerts (rule_key, host_id, subject, fingerprint, status, message, started_at)
              VALUES (?, ?, ?, ?, 'firing', ?, ?)
              SQL
          end
        end
        return unless created
        alert = find(created)
        return unless alert
        Log.info { "alert #{print} is firing" }
        Events.publish("alerts", "fired", alert)
        Notifier.dispatch(notification_for(alert, "firing"))
      end

      def self.resolve(rule_key : String, subject : String, host_id : Int64? = nil) : Nil
        print = fingerprint(rule_key, subject)
        now = Monitoring.now_unix
        current = Hotdish.db.reader.query_one?("SELECT #{Alert::COLUMNS} FROM alerts WHERE fingerprint = ? AND status = 'firing'", print) { |rs| Alert.from_rs(rs) }
        return unless current
        return if host_id && current.host_id != host_id
        changed = Hotdish.db.writer.exec("UPDATE alerts SET status = 'resolved', resolved_at = ? WHERE id = ? AND status = 'firing'", now, current.id).rows_affected
        return if changed == 0
        resolved = find(current.id) || return
        Log.info { "alert #{print} cleared" }
        Events.publish("alerts", "resolved", resolved)
        Notifier.dispatch(notification_for(resolved, "resolved"))
      end

      def self.acknowledge(id : Int64, actor : Audit::Actor) : Bool
        now = Monitoring.now_unix
        changed = Hotdish.db.writer.exec(<<-SQL, now, actor.name, id).rows_affected
          UPDATE alerts SET acknowledged_at = ?, acknowledged_by = ? WHERE id = ? AND status = 'firing' AND acknowledged_at IS NULL
          SQL
        if changed > 0
          alert = find(id)
          Audit.record("alert.acknowledge", actor, target: "alert:#{id}", details: {"rule" => alert.try(&.rule_key) || "", "subject" => alert.try(&.subject) || ""})
          Events.publish("alerts", "acknowledged", alert) if alert
          return true
        end
        existing = find(id)
        !existing.nil? && existing.firing?
      end

      def self.renotify : Int32
        hours = Settings.int("alerts.renotify_hours")
        now = Monitoring.now_unix
        cutoff = now - hours * 3600
        pending = Hotdish.db.reader.query_all(<<-SQL) { |rs| Alert.from_rs(rs) }
          SELECT #{Alert::COLUMNS} FROM alerts WHERE status = 'firing' AND acknowledged_at IS NULL
          SQL
        due = pending.select do |alert|
          next false if Notifier.pending?(alert.id)
          last = alert.last_notified_at
          last.nil? || (hours > 0 && last <= cutoff)
        end
        due.each { |alert| Notifier.dispatch(notification_for(alert, alert.last_notified_at.nil? ? "firing" : "reminder")) }
        due.size
      end

      def self.mark_notified(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE alerts SET last_notified_at = ? WHERE id = ? AND status = 'firing'", Monitoring.now_unix, id)
      end

      def self.find(id : Int64) : Alert?
        Hotdish.db.reader.query_one?("SELECT #{Alert::COLUMNS} FROM alerts WHERE id = ?", id) { |rs| Alert.from_rs(rs) }
      end

      def self.firing : Array(Alert)
        Hotdish.db.reader.query_all("SELECT #{Alert::COLUMNS} FROM alerts WHERE status = 'firing' ORDER BY started_at DESC, id DESC") { |rs| Alert.from_rs(rs) }
      end

      def self.firing_for(rule_key : String) : Array(Alert)
        Hotdish.db.reader.query_all("SELECT #{Alert::COLUMNS} FROM alerts WHERE status = 'firing' AND rule_key = ?", rule_key) { |rs| Alert.from_rs(rs) }
      end

      def self.history(limit : Int32 = 25, offset : Int32 = 0) : Array(Alert)
        Hotdish.db.reader.query_all(<<-SQL, limit, offset) { |rs| Alert.from_rs(rs) }
          SELECT #{Alert::COLUMNS} FROM alerts WHERE status = 'resolved' ORDER BY resolved_at DESC, id DESC LIMIT ? OFFSET ?
          SQL
      end

      def self.history_count : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM alerts WHERE status = 'resolved'", as: Int64)
      end

      def self.notification_for(alert : Alert, kind : String) : Notification
        host = alert.host_id.try { |id| Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String) }
        status = kind == "resolved" ? "resolved" : "firing"
        Notification.new(kind, alert.rule_key, Rules.name_for(alert.rule_key), alert.subject, status, alert.message, host, alert.started_at, alert.resolved_at, alert.id)
      end
    end
  end
end
