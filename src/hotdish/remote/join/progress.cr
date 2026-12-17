module Hotdish
  module Remote
    module Join
      class Progress
        def progress(row : Row, step : String) : Nil
          raise Error.new("unknown step") unless STEPS.has_key?(step)
          raise Error.new("this command hasn't started yet") unless row.running?
          Hotdish.db.writer.exec("UPDATE host_joins SET step = ?, updated_at = unixepoch() WHERE id = ?", step, row.id)
          announce(row.id)
        end

        def status(row : Row) : String
          return "connected" if row.status == "connected"
          name = row.name || return "waiting"
          id = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? AND kind = 'remote'", name, as: Int64)
          return "waiting" unless id
          Remote::Controller.registry.remote?(id).try(&.online?) ? "connected" : "waiting"
        end

        def failed(id : Int64, message : String) : Nil
          Hotdish.db.writer.exec("UPDATE host_joins SET status = 'failed', error = ?, updated_at = unixepoch() WHERE id = ?", message[0, 1000], id)
          Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE used_at IS NULL AND token_hash IN (SELECT token_hash FROM host_joins WHERE id = ?)", id)
          announce(id)
        end

        def connected(id : Int64) : Nil
          Hotdish.db.writer.exec("UPDATE host_joins SET status = 'connected', step = NULL, updated_at = unixepoch() WHERE id = ?", id)
          announce(id)
        end

        def announce(id : Int64) : Nil
          Events.publish("join:#{id}", "status", view(Repository.new.find(id)))
        end

        def view(row : Row?, now : Int64 = Time.utc.to_unix) : View
          return View.new("gone", nil, nil, nil, 0_i64) unless row
          status = row.status == "waiting" && row.expired?(now) ? "expired" : row.status
          View.new(status, row.job_id, row.error, row.step_text, row.minutes_left(now))
        end

        def quiet_text(step : String?, span : Time::Span) : String
          minutes = {span.total_minutes.round.to_i, 1}.max
          waited = minutes == 1 ? "a minute" : "#{minutes} minutes"
          if step == "bridge"
            "no word from the host for #{waited} since it started moving its network onto the bridge. If the bridge didn't work, the host puts its old network back by itself within 3 minutes and the command stops there. If you still can't reach the host, use your provider's console and read /var/log/hotdish-join.log on it"
          else
            "no word from the host for #{waited}. The command may still be working, or it may have stopped or lost its connection to the panel. /var/log/hotdish-join.log on the host says which"
          end
        end
      end
    end
  end
end
