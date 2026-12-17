module Hotdish
  module Remote
    module PanelMove
      class Adoption
        def adopt_on_boot : Nil
          if incoming = Settings.string(INCOMING).to_i64?
            Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded', error = NULL, finished_at = unixepoch() WHERE id = ? AND status IN ('queued', 'running', 'waiting')", incoming)
            Jobs::DatabaseReporter.new(incoming).log("the panel came up on its new machine") if Jobs.find(incoming)
            Settings.delete(INCOMING)
            Log.info { "this panel was moved here by job #{incoming}" }
          end
          Settings.delete(JOB)
          if Settings.string(FORGET_LOCAL) == "1"
            local = Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE kind = 'local'", as: Int64)
            local.each do |id|
              count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE host_id = ? AND status != 'deleting'", id, as: Int64)
              next unless count == 0
              Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline', accepts_new_vms = 0 WHERE id = ?", id)
            end
            Settings.delete(FORGET_LOCAL)
          end
        end
      end
    end
  end
end
