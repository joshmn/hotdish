require "../kemal_support"
require "json"
require "../helpers"
require "../../backups/service"
require "../../backups/scheduler"

module Hotdish
  module Web
    module Routes
      module Backups
        extend Helpers

        alias BK = ::Hotdish::Backups

        record Row,
          vm : ::Hotdish::VMs::VM,
          schedule : BK::Schedule,
          last : BK::Backup?,
          next_at : Int64?,
          drill : BK::Drill?,
          job : ::Hotdish::Jobs::Job?

        def self.draw : Nil
          get "/backups" do |env|
            title = "Backups"
            nav = "backups"
            configured = !::Hotdish::S3.target?.nil?
            rows = rows_for_all
            database = BK::Store.database_backups(1).first?
            env.set "scripts", "js/backups.js"
            render "src/views/backups/index.ecr", "src/views/layout.ecr"
          end

          get "/backups/vms/:name" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            title = "#{vm.name} backups"
            nav = "backups"
            configured = !::Hotdish::S3.target?.nil?
            schedule = BK::Service.schedule(vm.id)
            backups = BK::Service.list(vm.id)
            drills = BK::Service.drills(vm.id)
            last, next_at = BK::Service.last_and_next(vm.id)
            jobs = active_jobs(vm)
            env.set "scripts", "js/backups.js"
            render "src/views/backups/vm.ecr", "src/views/layout.ecr"
          end

          post "/backups/vms/:name/backup" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = "/backups/vms/#{URI.encode_path(vm.name)}"
            begin
              BK::Service.backup_now(vm, actor(env))
              redirect_with(env, back, "success", "Backing up #{vm.name}.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", ex.message || "Backup didn't start.")
            end
          end

          post "/backups/vms/:name/drill" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = "/backups/vms/#{URI.encode_path(vm.name)}"
            begin
              if BK::Service.run_drill(vm, actor(env))
                redirect_with(env, back, "success", "Running a restore drill of #{vm.name}.")
              else
                redirect_with(env, back, "warning", "The host doesn't have room for a drill right now, so Hot Dish skipped it.")
              end
            rescue ex : BK::Error
              redirect_with(env, back, "danger", ex.message || "Drill didn't start.")
            end
          end

          post "/backups/vms/:name/schedule" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = "/backups/vms/#{URI.encode_path(vm.name)}"
            form = env.params.body
            begin
              BK::Service.update_schedule(
                vm.id,
                form["frequency"]? || "daily",
                int(form, "hour", 3), int(form, "weekday", 0),
                int(form, "keep_daily", 7), int(form, "keep_weekly", 4),
                int(form, "drill_interval_days", 30),
                actor(env)
              )
              redirect_with(env, back, "success", "Schedule saved.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", ex.message || "Schedule wasn't saved.")
            end
          end

          post "/backups/:id/restore" do |env|
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            next not_found(env) unless backup
            back = "/backups/vms/#{URI.encode_path(backup.vm_name)}"
            form = env.params.body
            mode = form["mode"]? || ""
            begin
              BK::Service.restore(backup.id, mode, form["typed_name"]?.try(&.strip), form["name"]?, actor(env))
              message = mode == "in_place" ? "Restoring #{backup.vm_name} in place." : "Restoring #{backup.vm_name} as #{(form["name"]? || "").strip.downcase}."
              redirect_with(env, back, "success", message)
            rescue ex : BK::Error | ::Hotdish::VMs::Error
              redirect_with(env, back, "danger", ex.message || "Restore didn't start.")
            end
          end

          post "/backups/jobs/:id/cancel" do |env|
            back = safe_return(env.params.body["return"]?)
            id = env.params.url["id"].to_i64?
            next not_found(env) unless id
            begin
              accepted = BK::Service.cancel(id, actor(env))
              redirect_with(env, back, accepted ? "success" : "warning", accepted ? "Cancel requested." : "That job isn't running.")
            rescue BK::NotFound
              not_found(env)
            end
          end

          get "/backups/key" do |env|
            title = "Backup key"
            nav = "backups"
            recipient = ::Hotdish::Keys.age_recipient
            confirmed = Web.age_key_confirmed?
            env.set "scripts", "js/backups.js"
            render "src/views/backups/key.ecr", "src/views/layout.ecr"
          end

          post "/backups/key/identity" do |env|
            if env.current_user.try(&.api_token?)
              env.response.status_code = 403
              env.response.content_type = "text/plain"
              next "the backup key can only be downloaded from a signed-in browser session"
            end
            if Web.age_key_confirmed?
              next redirect_with(env, "/backups/key", "warning", "The key was already confirmed as stored, so the download is closed. Use the recovery kit.")
            end
            ::Hotdish::Audit.record("backup.key_download", actor(env), target: "backup-key")
            headers = env.response.headers
            headers["Content-Type"] = "application/octet-stream"
            headers["Content-Disposition"] = %(attachment; filename="hotdish-backup-key.txt")
            headers["Cache-Control"] = "no-store"
            ::Hotdish::Keys.age_identity
          end

          post "/backups/key/confirm" do |env|
            if env.params.body["stored"]? == "on"
              ::Hotdish::Settings.set("backup.age_key_confirmed", "true")
              ::Hotdish::Audit.record("backup.key_confirmed", actor(env), target: "backup-key")
              redirect_with(env, "/backups/key", "success", "Marked the backup key as saved.")
            else
              redirect_with(env, "/backups/key", "danger", "Tick the box once the private key is saved somewhere that isn't this panel.")
            end
          end

          post "/backups/key/kit" do |env|
            passphrase = env.params.body["passphrase"]? || ""
            if passphrase.size < 12
              next redirect_with(env, "/backups/key", "danger", "The passphrase needs at least 12 characters.")
            end
            kit = ::Hotdish::Keys.recovery_kit(passphrase)
            ::Hotdish::Audit.record("backup.recovery_kit", actor(env), target: "backup-key")
            headers = env.response.headers
            headers["Content-Type"] = "application/octet-stream"
            headers["Content-Disposition"] = %(attachment; filename="hotdish-recovery-kit.bin")
            headers["Cache-Control"] = "no-store"
            env.response.write(kit)
            ""
          end

          post "/api/v1/vms/:name/backups" do |env|
            env.response.content_type = "application/json"
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next api_error(env, 404, "no vm named #{env.params.url["name"]}") unless vm
            begin
              job_id = BK::Service.backup_now(vm, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            rescue ex : BK::Error
              api_error(env, status_for(ex), ex.message || "backup didn't start")
            end
          end

          get "/api/v1/vms/:name/backups" do |env|
            env.response.content_type = "application/json"
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next api_error(env, 404, "no vm named #{env.params.url["name"]}") unless vm
            schedule = BK::Service.schedule(vm.id)
            last, next_at = BK::Service.last_and_next(vm.id)
            {
              backups:  BK::Service.list(vm.id).map { |backup| backup_json(backup) },
              schedule: schedule,
              last:     last,
              next:     next_at,
            }.to_json
          end

          post "/api/v1/backups/:id/restore" do |env|
            env.response.content_type = "application/json"
            backup_id = env.params.url["id"].to_i64?
            next api_error(env, 404, "no such backup") unless backup_id
            body = begin
              env.params.json
            rescue JSON::ParseException | Kemal::Exceptions::BadRequest
              next api_error(env, 400, "body must be json")
            end
            mode = json_string(body, "mode")
            unless mode && {"in_place", "new"}.includes?(mode)
              next api_error(env, 422, "mode must be in_place or new")
            end
            begin
              job_id = BK::Service.restore(backup_id, mode, json_string(body, "confirm"), json_string(body, "as"), actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            rescue ex : BK::Error | ::Hotdish::VMs::Error
              api_error(env, status_for(ex), ex.message || "restore didn't start")
            end
          end
        end

        def self.rows_for_all : Array(Row)
          vms = ::Hotdish::VMs::Repo.all
          times = BK::Service.last_and_next_all(vms.map(&.id))
          vms.map do |vm|
            _, next_at = times[vm.id]? || {nil, nil}
            Row.new(vm, BK::Service.schedule(vm.id), BK::Store.latest(vm.id), next_at, BK::Store.last_drill(vm.id), active_jobs(vm).first?)
          end
        end

        def self.active_jobs(vm : ::Hotdish::VMs::VM) : Array(::Hotdish::Jobs::Job)
          ::Hotdish::Jobs.recent(20, vm.id).select { |job| !job.finished? && job.kind.in?("backup", "restore", "drill") }
        end

        def self.backup_json(backup : BK::Backup)
          {
            id:            backup.id,
            kind:          backup.kind,
            status:        backup.status,
            object_prefix: backup.object_prefix,
            size_bytes:    backup.size_bytes,
            sha256:        backup.sha256,
            duration_ms:   backup.duration_ms,
            error:         backup.error,
            job_id:        backup.job_id,
            started_at:    backup.started_at,
            finished_at:   backup.finished_at,
          }
        end

        def self.json_string(body, key : String) : String?
          body[key]?.try { |value| value.as?(String) }
        end

        def self.int(form : HTTP::Params, key : String, default : Int32) : Int32
          form[key]?.try(&.strip.to_i?) || default
        end

        def self.safe_return(path : String?) : String
          path && path.starts_with?("/backups") && !path.starts_with?("//") ? path : "/backups"
        end

        def self.not_found(env : HTTP::Server::Context) : String
          env.response.status_code = 404
          env.response.content_type = "text/plain"
          "not found"
        end

        def self.api_error(env : HTTP::Server::Context, status : Int32, message : String) : String
          env.response.status_code = status
          env.response.content_type = "application/json"
          {error: message}.to_json
        end

        def self.status_for(error : Exception) : Int32
          case error
          when BK::NotFound                    then 404
          when BK::ValidationError             then 422
          when BK::ProtectedError              then 409
          when BK::CapacityError               then 409
          when BK::Unavailable                 then 503
          when ::Hotdish::VMs::PoolEmptyError  then 409
          when ::Hotdish::VMs::ValidationError then 422
          else                                      400
          end
        end
      end
    end
  end
end
