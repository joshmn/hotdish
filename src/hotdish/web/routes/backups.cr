require "../kemal_support"
require "json"
require "uri"
require "../helpers"
require "../../backups/service"
require "../../backups/scheduler"
require "../../backups/pruner"
require "../presenters/backups_presenter"
require "../presenters/job_text"
require "../presenters/job_subjects"

module Hotdish
  module Web
    module Routes
      module Backups
        extend Helpers

        alias BK = ::Hotdish::Backups
        alias Presenter = ::Hotdish::Web::BackupsPresenter

        def self.draw : Nil
          get "/backups" do |env|
            title = "Backups"
            nav = "backups"
            readiness = Presenter.readiness
            rows = Presenter.index_rows
            totals = Presenter.totals
            database = BK::Store.database_backups(1).first?
            env.set "scripts", "js/backups.js"
            render "src/views/backups/index.ecr", "src/views/layout.ecr"
          end

          get "/backups/vms/:name" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            title = "#{vm.name} backup schedule"
            nav = "backups"
            schedule = BK::Service.schedule(vm.id)
            drills = BK::Service.drills(vm.id)
            _, next_at = BK::Service.last_and_next(vm.id)
            has_backup = !BK::Store.latest_success(vm.id).nil?
            readiness = Presenter.readiness(vm.host_id)
            recent_jobs = ::Hotdish::Jobs.for_vm_backups(vm.id, 20)
            subject_paths = JobSubjects.paths_for(recent_jobs)
            render "src/views/backups/vm.ecr", "src/views/layout.ecr"
          end

          post "/backups/vms/:name/backup" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = safe_return(env.params.body["return"]?, Presenter.vm_tab_path(vm.name))
            readiness = Presenter.readiness(vm.host_id)
            next redirect_with(env, back, "danger", missing_text(readiness)) unless readiness.ready?
            begin
              BK::Service.backup_now(vm, actor(env))
              redirect_with(env, back, "success", "Backing up #{vm.name}.")
            rescue ex : BK::Error | ::Hotdish::Keys::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The backup didn't start"))
            end
          end

          post "/backups/vms/:name/drill" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = Presenter.schedule_path(vm.name)
            begin
              if BK::Service.run_drill(vm, actor(env))
                redirect_with(env, back, "success", "Running a restore drill of #{vm.name}.")
              else
                redirect_with(env, back, "warning", "The host doesn't have room for a drill right now, so Hot Dish skipped it.")
              end
            rescue ex : BK::Error | ::Hotdish::Keys::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The drill didn't start"))
            end
          end

          post "/backups/vms/:name/schedule" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = Presenter.schedule_path(vm.name)
            form = env.params.body
            begin
              BK::Service.update_schedule(
                vm.id,
                form["frequency"]? || "daily",
                int(form, "hour", 3), int(form, "weekday", 0),
                int(form, "keep_daily", 7), int(form, "keep_weekly", 4),
                int(form, "drill_interval_days", 30),
                actor(env),
                full_every_field(form)
              )
              redirect_with(env, back, "success", "Schedule saved.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The schedule wasn't saved"))
            end
          end

          post "/backups/:id/restore" do |env|
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            next not_found(env) unless backup
            form = env.params.body
            back = safe_return(form["return"]?, Presenter.vm_tab_path(backup.vm_name))
            mode = form["mode"]? || ""
            new_name = (form["name"]? || "").strip.downcase
            begin
              host_id = host_ref(form["host_id"]?)
              address = form_address(form)
              job_id = BK::Service.restore(backup.id, mode, form["typed_name"]?.try(&.strip), new_name, actor(env), host_id, address)
              if mode == "in_place"
                redirect_with(env, "/jobs/#{job_id}", "success", "Restoring #{backup.vm_name} from the backup of #{timestamp(backup.started_at)}.")
              else
                redirect_with(env, "/vms/#{URI.encode_path_segment(new_name)}", "success", "Restoring #{backup.vm_name} as a new VM named #{new_name}.")
              end
            rescue ex : BK::Error | ::Hotdish::VMs::Error | ::Hotdish::Keys::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The restore didn't start"))
            end
          end

          post "/backups/:id/delete" do |env|
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            next not_found(env) unless backup && backup.kind != "database"
            back = safe_return(env.params.body["return"]?, Presenter.vm_tab_path(backup.vm_name))
            begin
              delete_backup(backup, actor(env))
              redirect_with(env, back, "success", "Deleting the backup from #{timestamp(backup.started_at)}.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The backup wasn't deleted"))
            end
          end

          get "/backups/:id/manifest" do |env|
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            manifest = backup.try(&.manifest)
            next not_found(env) unless backup && manifest && backup.kind != "database"
            stamp = BK::Naming.timestamp(backup.started_time)
            safe_name = backup.vm_name.gsub(/[^a-z0-9-]/, "")
            headers = env.response.headers
            headers["Content-Type"] = "application/json"
            headers["Content-Disposition"] = %(attachment; filename="#{safe_name}-#{stamp}-manifest.json")
            manifest
          end

          post "/backups/jobs/:id/cancel" do |env|
            back = safe_return(env.params.body["return"]?)
            id = env.params.url["id"].to_i64?
            next not_found(env) unless id
            begin
              accepted = BK::Service.cancel(id, actor(env))
              redirect_with(env, back, accepted ? "success" : "warning", accepted ? "Asked the job to stop." : "That job isn't running.")
            rescue BK::NotFound
              not_found(env)
            end
          end

          get "/backups/key" do |env|
            title = "Backup key"
            nav = "backups"
            recipient = begin
              ::Hotdish::Keys.age_recipient
            rescue ::Hotdish::Keys::Error
              nil
            end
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
              next redirect_with(env, "/backups/key", "warning", "You already marked the key as stored, so it can't be downloaded again. Use the recovery kit if you need a copy.")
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
            rescue ex : BK::Error | ::Hotdish::Keys::Error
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
              host = body["host"]?
              host_id = host_ref(host.as?(Int64).try(&.to_s) || host.as?(String))
              job_id = BK::Service.restore(backup_id, mode, json_string(body, "confirm"), json_string(body, "as"), actor(env), host_id, json_string(body, "address").try(&.strip))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            rescue ex : BK::Error | ::Hotdish::VMs::Error | ::Hotdish::Keys::Error
              api_error(env, status_for(ex), ex.message || "restore didn't start")
            end
          end
        end

        def self.delete_backup(backup : BK::Backup, actor : ::Hotdish::Audit::Actor) : Int64
          raise BK::Error.new("only successful backups can be deleted") unless backup.restorable?
          raise BK::Error.new("a restore, a drill or another delete is using this backup, wait for it to finish") if Presenter.in_use?(backup.id)
          dependents = BK::Store.dependents(backup.id)
          unless dependents.empty?
            raise BK::Error.new("#{dependents.size} later #{dependents.size == 1 ? "backup builds" : "backups build"} on this one and can't be restored without it, so delete #{dependents.size == 1 ? "that one" : "those"} first")
          end
          target = BK::S3Targets.for_host(backup.host_id)
          ::Hotdish::Audit.record("backup.delete", actor, target: "vm:#{backup.vm_name}", details: {"backup_id" => backup.id.to_s, "prefix" => backup.object_prefix})
          ::Hotdish::Jobs.enqueue("backup_delete", host_id: backup.host_id, actor: actor, vm_id: backup.vm_id, params: {"backup_id" => backup.id.to_s}, subject: ::Hotdish::Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at)) do |reporter|
            BK::Pruner.delete(::Hotdish::S3::Client.new(target), backup, reporter)
          end
        end

        def self.missing_text(readiness : Presenter::Readiness) : String
          missing = [] of String
          missing << "S3 isn't set up" unless readiness.s3
          missing << "the backup key is missing" unless readiness.key
          "Backups can't run: #{missing.join(" and ")}."
        end

        def self.backup_json(backup : BK::Backup)
          earlier = BK::Chain.depends_on(backup)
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
            full:          backup.full?,
            parent_id:     backup.parent_id,
            depends_on:    earlier.map(&.id),
            restore_bytes: earlier.sum(0_i64) { |member| member.size_bytes || 0_i64 } + (backup.size_bytes || 0_i64),
          }
        end

        def self.host_ref(raw : String?) : Int64?
          value = raw.try(&.strip).presence || return
          return value.to_i64 if value.to_i64?
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", value, as: Int64) || raise BK::ValidationError.new("no host named #{value}")
        end

        def self.full_every_field(form : HTTP::Params) : Int32?
          raw = form["full_every_days"]?
          return BK::Service::KEEP_FULL_EVERY if raw.nil?
          text = raw.strip
          return nil if text.empty?
          text.to_i? || raise BK::ValidationError.new("full backup interval has to be a number of days, or blank to use the default")
        end

        def self.form_address(form : HTTP::Params) : String?
          mode = form["address_mode"]?
          return if mode == "auto"
          value = form["address"]?.try(&.strip).presence
          raise BK::ValidationError.new("choose an address, or let it use the next free one") if mode == "pick" && value.nil?
          value
        end

        def self.json_string(body, key : String) : String?
          body[key]?.try { |value| value.as?(String) }
        end

        def self.int(form : HTTP::Params, key : String, default : Int32) : Int32
          form[key]?.try(&.strip.to_i?) || default
        end

        def self.safe_return(path : String?, fallback : String = "/backups") : String
          return fallback unless path
          return fallback if path.starts_with?("//") || path.includes?('\\') || path.includes?("://")
          path.starts_with?("/backups") || path.starts_with?("/vms/") ? path : fallback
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
          when ::Hotdish::Keys::Error          then 503
          when ::Hotdish::VMs::PoolEmptyError  then 409
          when ::Hotdish::VMs::ValidationError then 422
          else                                      400
          end
        end
      end
    end
  end
end
