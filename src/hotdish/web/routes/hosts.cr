require "kemal"
require "json"
require "../helpers"
require "../../remote/enrollment"
require "../../remote/controller"

module Hotdish
  module Web
    module Routes
      module Hosts
        extend Helpers

        record Row,
          id : Int64,
          name : String,
          kind : String,
          status : String,
          agent_version : String?,
          arch : String?,
          last_seen_at : Int64?,
          behind_events : Int64,
          vm_count : Int64,
          connected : Bool,
          flagged_outdated : Bool,
          s3_custom : Bool,
          s3_prefix : String do
          def local? : Bool
            kind == "local"
          end

          def outdated? : Bool
            version = agent_version
            !local? && (flagged_outdated || (!version.nil? && !Remote.version_at_least?(version)))
          end

          def to_json_hash
            {
              id:            id,
              name:          name,
              kind:          kind,
              status:        status,
              agent_version: agent_version,
              arch:          arch,
              last_seen_at:  last_seen_at,
              behind_events: behind_events,
              vm_count:      vm_count,
              connected:     connected,
              outdated:      outdated?,
              s3_custom:     s3_custom,
            }
          end
        end

        def self.draw : Nil
          get "/hosts" do |env|
            page(env)
          end

          post "/hosts" do |env|
            add(env)
          end

          post "/hosts/:id/remove" do |env|
            remove(env)
          end

          post "/hosts/:id/s3" do |env|
            save_s3(env)
          end

          post "/hosts/:id/upgrade" do |env|
            upgrade(env)
          end

          get "/api/v1/hosts" do |env|
            env.response.content_type = "application/json"
            {hosts: rows.map(&.to_json_hash)}.to_json
          end
        end

        def self.rows : Array(Row)
          Hotdish.db.reader.query_all(<<-SQL) do |rs|
            SELECT h.id, h.name, h.kind, h.status, h.agent_version, h.arch, h.last_seen_at, h.behind_events,
              (SELECT COUNT(*) FROM vms WHERE vms.host_id = h.id), h.outdated,
              (h.s3_access_key IS NOT NULL AND h.s3_secret_key IS NOT NULL), COALESCE(h.s3_prefix, '')
            FROM hosts h ORDER BY h.id
            SQL
            id = rs.read(Int64)
            name = rs.read(String)
            kind = rs.read(String)
            status = rs.read(String)
            version = rs.read(String?)
            arch = rs.read(String?)
            seen = rs.read(Int64?)
            behind = rs.read(Int64)
            vms = rs.read(Int64)
            flagged = rs.read(Int64) == 1
            custom = rs.read(Int64) == 1
            prefix = rs.read(String)
            Row.new(id, name, kind, status, version, arch, seen, behind, vms, Remote::Controller.registry.remote?(id).try(&.online?) || false, flagged, custom, prefix)
          end
        end

        def self.panel_url(env : HTTP::Server::Context) : String
          configured = Settings.get("agent.public_url").to_s.strip
          return configured unless configured.empty?
          host = Remote.url_host(env.request.headers["Host"]? || "panel")
          _, port = Remote.split_address(Remote.listen_address)
          "https://#{host}:#{port}"
        end

        def self.page(env : HTTP::Server::Context, error : String? = nil, name : String = "", new_token : String? = nil, new_name : String? = nil) : String
          title = "Hosts"
          nav = "hosts"
          hosts = rows
          command = new_token ? "hotdish agent enroll #{new_token} --panel #{panel_url(env)}" : nil
          min_version = Remote::MIN_AGENT_VERSION
          s3_global = !Settings.string("s3.bucket").empty?
          env.set "scripts", "js/system.js"
          render "src/views/hosts/index.ecr", "src/views/layout.ecr"
        end

        def self.add(env : HTTP::Server::Context) : String?
          name = (env.params.body["name"]? || "").strip
          begin
            token = Remote::Enrollment.create_token(name, actor(env))
            page(env, nil, "", token, name)
          rescue error : Remote::EnrollmentError
            env.response.status_code = 422
            page(env, error.message, name)
          end
        end

        def self.find(env : HTTP::Server::Context) : Row?
          id = env.params.url["id"]?.try(&.to_i64?)
          id ? rows.find { |row| row.id == id } : nil
        end

        def self.remove(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          if message = removal_error(row, env.params.body["confirm"]? || "")
            return redirect_with(env, "/hosts", "error", message)
          end
          delete_host(row.id)
          Hotdish::Audit.record("host.remove", actor(env), target: "host:#{row.name}")
          redirect_with(env, "/hosts", "success", "Removed #{row.name}. Its agent can't connect to the panel any more.")
        end

        def self.removal_error(row : Row, confirm : String) : String?
          return "The local host is the panel's own machine, so it can't be removed." if row.local?
          return "Type #{row.name} to confirm removing it." unless confirm == row.name
          return "#{row.name} still has #{row.vm_count} #{row.vm_count == 1 ? "VM" : "VMs"}. Delete or move them off it first." if row.vm_count > 0
          nil
        end

        def self.save_s3(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(env, "/hosts", "error", "The local host uses the panel's S3 settings, so there's nothing to set here.") if row.local?
          box = Hotdish.secret_box
          if env.params.body["clear"]?
            Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = NULL, s3_secret_key = NULL, s3_prefix = NULL WHERE id = ?", row.id)
            Hotdish::Audit.record("host.s3_cleared", actor(env), target: "host:#{row.name}")
            Remote::Controller.push_config(row.id)
            return redirect_with(env, "/hosts", "success", "#{row.name} uses the panel's S3 key again.")
          end
          access = (env.params.body["s3_access_key"]? || "").strip
          secret = (env.params.body["s3_secret_key"]? || "").strip
          prefix = (env.params.body["s3_prefix"]? || "").strip.strip('/')
          if access.empty? || secret.empty?
            return redirect_with(env, "/hosts", "error", "Enter both the access key and the secret key.")
          end
          Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix.empty? ? nil : prefix, row.id)
          Hotdish::Audit.record("host.s3_set", actor(env), target: "host:#{row.name}")
          Remote::Controller.push_config(row.id)
          redirect_with(env, "/hosts", "success", "Saved the S3 key for #{row.name} and sent it to the host.")
        end

        def self.delete_host(id : Int64) : Nil
          name = Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
          Hotdish.db.transaction do |conn|
            name.try { |value| conn.exec("DELETE FROM enrollment_tokens WHERE host_name = ?", value) }
            conn.exec("DELETE FROM remote_applied_events WHERE host_id = ?", id)
            conn.exec("DELETE FROM backups WHERE host_id = ?", id)
            conn.exec("DELETE FROM jobs WHERE host_id = ?", id)
            conn.exec("DELETE FROM subnets WHERE host_id = ?", id)
            conn.exec("DELETE FROM metrics_1m WHERE host_id = ?", id)
            conn.exec("DELETE FROM metrics_1h WHERE host_id = ?", id)
            conn.exec("UPDATE alerts SET host_id = NULL WHERE host_id = ?", id)
            conn.exec("DELETE FROM hosts WHERE id = ?", id)
          end
          Remote::Controller.registry.forget(id)
          Remote::Controller.liveness.forget(id)
          Hotdish::Hosts.unregister(id)
        end

        def self.upgrade(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(env, "/hosts", "error", "The local host runs the panel's own binary, so it upgrades when the panel does.") if row.local?
          Remote::Controller.upgrade_agent(row.id, actor(env))
          redirect_with(env, "/hosts", "success", "Asked #{row.name} to upgrade. It restarts and reconnects on its own.")
        rescue error : Host::Error | Remote::Error
          redirect_with(env, "/hosts", "error", error.message || "Couldn't start the agent upgrade.")
        end
      end
    end
  end
end
