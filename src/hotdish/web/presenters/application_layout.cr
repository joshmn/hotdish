require "../helpers"
require "../../remote/panel_move"

module Hotdish
  module Web
    module Presenters
      record ApplicationLayout,
        firing_alerts : String?,
        running_jobs : Int64,
        username : String,
        panel_move_job : Int64?,
        backup_key_warning : Bool,
        flashes : Array({String, String}),
        version : String do
        def self.load(context : HTTP::Server::Context) : self
          firing = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM alerts WHERE status = 'firing'", as: Int64)
          running = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE status IN ('queued', 'waiting', 'running')", as: Int64)
          new(
            firing > 0 ? firing.to_s : nil,
            running,
            context.current_user.try(&.username) || "Account",
            Hotdish::Remote::PanelMove.moving_job,
            !Settings.bool("backup.age_key_confirmed") && context.request.path != "/backups/key",
            Web.take_flashes(context),
            Hotdish.version_text
          )
        end
      end
    end
  end
end
