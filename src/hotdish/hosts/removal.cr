module Hotdish
  module Hosts
    module Removal
      def self.delete(id : Int64) : Nil
        name = Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
        Hotdish.db.transaction do |conn|
          name.try { |value| conn.exec("DELETE FROM enrollment_tokens WHERE host_name = ?", value) }
          conn.exec("DELETE FROM remote_applied_events WHERE host_id = ?", id)
          conn.exec("DELETE FROM backups WHERE host_id = ?", id)
          conn.exec("DELETE FROM jobs WHERE host_id = ?", id)
          conn.exec("DELETE FROM subnets WHERE host_id = ?", id)
          conn.exec("DELETE FROM private_networks WHERE host_id = ?", id)
          conn.exec("DELETE FROM metrics_1m WHERE host_id = ?", id)
          conn.exec("DELETE FROM metrics_1h WHERE host_id = ?", id)
          conn.exec("DELETE FROM bandwidth_daily WHERE host_id = ?", id)
          conn.exec("UPDATE alerts SET host_id = NULL WHERE host_id = ?", id)
          conn.exec("DELETE FROM hosts WHERE id = ?", id)
        end
        Remote::Controller.registry.forget(id)
        Remote::Controller.liveness.forget(id)
        Hotdish::Hosts.unregister(id)
      end
    end
  end
end
