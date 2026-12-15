require "../forms/backup_schedule"
require "../presenters/backup_index_row"
require "../presenters/backup_restore"
require "json"
require "uri"
require "../controller"
require "../error_pages"
require "../../backups/service"
require "../../backups/scheduler"
require "../../backups/pruner"
require "../presenters/backups_presenter"
require "../presenters/backup_usage"
require "../presenters/job_text"
require "../presenters/job_subjects"

module Hotdish
  module Web
    module Controllers
      class BackupsController < Controller
        include Forms::BackupSchedule

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/backups", BackupsController, :index
            route :head, "/backups", BackupsController, :index
            route :get, "/backups/usage", BackupsController, :usage
            route :head, "/backups/usage", BackupsController, :usage
            route :get, "/backups/:id/restore", BackupsController, :restore_form
            route :head, "/backups/:id/restore", BackupsController, :restore_form
            route :get, "/api/v1/backups/:id/restore-estimate", BackupsController, :api_restore_estimate
            route :head, "/api/v1/backups/:id/restore-estimate", BackupsController, :api_restore_estimate
            route :get, "/backups/vms/:name", BackupsController, :vm
            route :head, "/backups/vms/:name", BackupsController, :vm
            route :post, "/backups/vms/:name/backup", BackupsController, :create
            route :post, "/backups/vms/:name/drill", BackupsController, :drill
            route :post, "/backups/vms/:name/schedule", BackupsController, :update_schedule
            route :post, "/backups/vms/:name/schedule/defaults", BackupsController, :reset_schedule
            route :get, "/api/v1/vms/:name/backups/schedule", BackupsController, :api_schedule
            route :head, "/api/v1/vms/:name/backups/schedule", BackupsController, :api_schedule
            route :put, "/api/v1/vms/:name/backups/schedule", BackupsController, :api_update_schedule
            route :post, "/backups/:id/restore", BackupsController, :restore
            route :post, "/backups/:id/delete", BackupsController, :destroy
            route :get, "/backups/:id/manifest", BackupsController, :manifest
            route :head, "/backups/:id/manifest", BackupsController, :manifest
            route :post, "/backups/jobs/:id/cancel", BackupsController, :cancel_job
            route :get, "/backups/key", BackupsController, :key
            route :head, "/backups/key", BackupsController, :key
            route :post, "/backups/key/identity", BackupsController, :identity
            route :post, "/backups/key/confirm", BackupsController, :confirm_key
            route :post, "/backups/key/kit", BackupsController, :recovery_kit
            route :post, "/api/v1/vms/:name/backups", BackupsController, :api_create
            route :get, "/api/v1/vms/:name/backups", BackupsController, :api_index
            route :head, "/api/v1/vms/:name/backups", BackupsController, :api_index
            route :post, "/api/v1/backups/:id/restore", BackupsController, :api_restore
          end
        end

        def index : String?
          title = "Backups"
          nav = "backups"
          readiness = Presenter.readiness
          rows = Presenter.index_rows.map { |row| Presenters::BackupIndexRow.build(row) }
          totals = Presenter.totals
          database = BK::Store.database_backups(1).first?
          deleted = Presenter.deleted_groups
          context.page.scripts = "js/backups.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "backups/index.ecr"
        end

        def usage : String?
          title = "Backup storage"
          nav = "backups"
          usage = ::Hotdish::Web::Presenters::BackupUsage.build
          destination = Presenter.destination
          application_layout = Presenters::ApplicationLayout.load(context)
          render "backups/usage.ecr"
        end

        def restore_form : String?
          backup = request.matched_route.params["id"].to_i64?.try { |id| BK::Store.backup(id) }
          return not_found unless backup && backup.restorable?
          if (vm_id = backup.vm_id) && (vm = ::Hotdish::VMs::Repo.find?(vm_id))
            Web.redirect(context, "#{Presenter.vm_tab_path(vm.name)}?restore=#{backup.id}#restore")
            return ""
          end
          title = "Restore #{backup.vm_name}"
          nav = "backups"
          panel = Presenter.panel_for(backup).copy_with(return_to: "/backups/#{backup.id}/restore")
          restore = Presenters::BackupRestore.build(panel)
          context.page.scripts = "js/vms.js js/backups.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "backups/restore.ecr"
        end

        def api_restore_estimate : String?
          context.response.content_type = "application/json"
          backup = request.matched_route.params["id"].to_i64?.try { |id| BK::Store.backup(id) }
          return api_error(404, "no such backup") unless backup && backup.restorable?
          host_id = begin
            host_ref(request.query_params["host"]?) || backup.host_id
          rescue ex : BK::Error
            return api_error(status_for(ex), ex.message || "no such host")
          end
          chain = Presenter.chain_infos([backup])[backup.id]?
          bytes = chain.try(&.restore_bytes) || backup.total_bytes
          estimate = Presenter.restore_estimate(host_id, bytes)
          {bytes: bytes, host_id: host_id, low_seconds: estimate.low, high_seconds: estimate.high, text: estimate.text, samples: estimate.samples, measured: estimate.measured?}.to_json
        end

        def vm : String?
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return not_found unless vm
          Web.redirect(context, Presenter.schedule_anchor(vm.name), 301)
          ""
        end

        def create : String?
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return not_found unless vm
          back = safe_return(RequestData.form(context)["return"]?, Presenter.vm_tab_path(vm.name))
          readiness = Presenter.readiness(vm.host_id)
          return redirect_with(context, back, "danger", missing_text(readiness)) unless readiness.ready?
          begin
            BK::Service.backup_now(vm, actor(context))
            redirect_with(context, back, "success", "Backing up #{vm.name}.")
          rescue ex : BK::Error | ::Hotdish::Keys::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The backup didn't start"))
          end
        end

        def drill : String?
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return not_found unless vm
          back = "#{Presenter.vm_tab_path(vm.name)}#drills"
          begin
            if BK::Service.run_drill(vm, actor(context))
              redirect_with(context, back, "success", "Running a restore drill of #{vm.name}.")
            else
              redirect_with(context, back, "warning", "The host doesn't have room for a drill right now, so Hot Dish skipped it.")
            end
          rescue ex : BK::Error | ::Hotdish::Keys::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The drill didn't start"))
          end
        end

        def update_schedule : String?
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return not_found unless vm
          back = Presenter.schedule_anchor(vm.name)
          form = RequestData.form(context)
          begin
            BK::Schedules.save(schedule_from_form(form, BK::Schedules.for_vm(vm.id)), actor(context))
            redirect_with(context, back, "success", "Schedule saved.")
          rescue ex : BK::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The schedule wasn't saved"))
          end
        end

        def reset_schedule : String?
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return not_found unless vm
          back = safe_return(RequestData.form(context)["return"]?, Presenter.schedule_anchor(vm.name))
          begin
            BK::Schedules.use_defaults(vm.id, actor(context))
            redirect_with(context, back, "success", "#{vm.name} uses the backup defaults again.")
          rescue ex : BK::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The schedule wasn't saved"))
          end
        end

        def api_schedule : String?
          context.response.content_type = "application/json"
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return api_error(404, "no vm named #{request.matched_route.params["name"]}") unless vm
          {schedule: schedule_json(BK::Schedules.for_vm(vm.id))}.to_json
        end

        def api_update_schedule : String?
          context.response.content_type = "application/json"
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return api_error(404, "no vm named #{request.matched_route.params["name"]}") unless vm
          body = begin
            RequestData.json(context).transform_values(&.raw)
          rescue RequestData::PayloadTooLarge
            return api_error(413, "the request body is too large")
          rescue JSON::ParseException | RequestData::BadRequest
            return api_error(400, "body must be json")
          end
          begin
            schedule = schedule_from_json(body, BK::Schedules.for_vm(vm.id))
            {schedule: schedule_json(BK::Schedules.save(schedule, actor(context)))}.to_json
          rescue ex : BK::Error
            api_error(status_for(ex), ex.message || "the schedule wasn't saved")
          end
        end

        def restore : String?
          backup = request.matched_route.params["id"].to_i64?.try { |id| BK::Store.backup(id) }
          return not_found unless backup
          form = RequestData.form(context)
          back = safe_return(form["return"]?, Presenter.vm_tab_path(backup.vm_name))
          mode = form["mode"]? || ""
          new_name = (form["name"]? || "").strip.downcase
          begin
            host_id = mode == "in_place" ? nil : host_ref(form["host_id"]?)
            address = mode == "in_place" ? nil : form_address(form)
            job_id = BK::Service.restore(backup.id, mode, form["typed_name"]?.try(&.strip), new_name, actor(context), host_id, address)
            if mode == "in_place"
              redirect_with(context, "/jobs/#{job_id}", "success", "Restoring #{backup.vm_name} from the backup of #{timestamp(backup.started_at)}.")
            else
              redirect_with(context, "/vms/#{URI.encode_path_segment(new_name)}", "success", "Restoring #{backup.vm_name} as a new VM named #{new_name}.")
            end
          rescue ex : BK::Error | ::Hotdish::VMs::Error | ::Hotdish::Keys::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The restore didn't start"))
          end
        end

        def destroy : String?
          backup = request.matched_route.params["id"].to_i64?.try { |id| BK::Store.backup(id) }
          return not_found unless backup && backup.kind != "database"
          back = safe_return(RequestData.form(context)["return"]?, Presenter.vm_tab_path(backup.vm_name))
          begin
            delete_backup(backup, actor(context))
            redirect_with(context, back, "success", "Deleting the backup from #{timestamp(backup.started_at)}.")
          rescue ex : BK::Error
            redirect_with(context, back, "danger", Presenter.sentence(ex.message, "The backup wasn't deleted"))
          end
        end

        def manifest : String?
          backup = request.matched_route.params["id"].to_i64?.try { |id| BK::Store.backup(id) }
          manifest = backup.try(&.manifest)
          return not_found unless backup && manifest && backup.kind != "database"
          stamp = BK::Naming.timestamp(backup.started_time)
          safe_name = backup.vm_name.gsub(/[^a-z0-9-]/, "")
          headers = context.response.headers
          headers["Content-Type"] = "application/json"
          headers["Content-Disposition"] = %(attachment; filename="#{safe_name}-#{stamp}-manifest.json")
          manifest
        end

        def cancel_job : String?
          back = safe_return(RequestData.form(context)["return"]?)
          id = request.matched_route.params["id"].to_i64?
          return not_found unless id
          begin
            accepted = BK::Service.cancel(id, actor(context))
            redirect_with(context, back, accepted ? "success" : "warning", accepted ? "Asked the job to stop." : "That job isn't running.")
          rescue BK::NotFound
            not_found
          end
        end

        def key : String?
          title = "Backup key"
          nav = "backups"
          recipient = begin
            ::Hotdish::Keys.age_recipient
          rescue ::Hotdish::Keys::Error
            nil
          end
          confirmed = Settings.bool("backup.age_key_confirmed")
          context.page.scripts = "js/backups.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "backups/key.ecr"
        end

        def identity : String?
          return refuse_token if context.current_user.try(&.api_token?)
          if Settings.bool("backup.age_key_confirmed")
            return redirect_with(context, "/backups/key", "warning", "You already marked the key as stored, so it can't be downloaded again. Use the recovery kit if you need a copy.")
          end
          ::Hotdish::Audit.record("backup.key_download", actor(context), target: "backup-key")
          headers = context.response.headers
          headers["Content-Type"] = "application/octet-stream"
          headers["Content-Disposition"] = %(attachment; filename="hotdish-backup-key.txt")
          headers["Cache-Control"] = "no-store"
          ::Hotdish::Keys.age_identity
        end

        def confirm_key : String?
          if RequestData.form(context)["stored"]? == "on"
            ::Hotdish::Settings.set("backup.age_key_confirmed", "true")
            ::Hotdish::Audit.record("backup.key_confirmed", actor(context), target: "backup-key")
            redirect_with(context, "/backups/key", "success", "Marked the backup key as saved.")
          else
            redirect_with(context, "/backups/key", "danger", "Tick the box once the private key is saved somewhere that isn't this panel.")
          end
        end

        def recovery_kit : String?
          return refuse_token if context.current_user.try(&.api_token?)
          passphrase = RequestData.form(context)["passphrase"]? || ""
          if passphrase.size < 12
            return redirect_with(context, "/backups/key", "danger", "The passphrase needs at least 12 characters.")
          end
          kit = ::Hotdish::Keys.recovery_kit(passphrase)
          ::Hotdish::Audit.record("backup.recovery_kit", actor(context), target: "backup-key")
          headers = context.response.headers
          headers["Content-Type"] = "application/octet-stream"
          headers["Content-Disposition"] = %(attachment; filename="hotdish-recovery-kit.bin")
          headers["Cache-Control"] = "no-store"
          context.response.write(kit)
          ""
        end

        def api_create : String?
          context.response.content_type = "application/json"
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return api_error(404, "no vm named #{request.matched_route.params["name"]}") unless vm
          readiness = Presenter.readiness(vm.host_id)
          return api_error(503, missing_text(readiness)) if readiness.s3 && !readiness.key
          begin
            job_id = BK::Service.backup_now(vm, actor(context))
            context.response.status_code = 202
            {job_id: job_id}.to_json
          rescue ex : BK::Error | ::Hotdish::Keys::Error
            api_error(status_for(ex), ex.message || "backup didn't start")
          end
        end

        def api_index : String?
          context.response.content_type = "application/json"
          vm = ::Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"])
          return api_error(404, "no vm named #{request.matched_route.params["name"]}") unless vm
          schedule = BK::Schedules.for_vm(vm.id)
          last, next_at = BK::Service.last_and_next(vm.id)
          {
            backups:  BK::Service.list(vm.id).map { |backup| backup_json(backup) },
            schedule: schedule_json(schedule),
            last:     last,
            return:   next_at,
          }.to_json
        end

        def api_restore : String?
          context.response.content_type = "application/json"
          backup_id = request.matched_route.params["id"].to_i64?
          return api_error(404, "no such backup") unless backup_id
          body = begin
            RequestData.json(context).transform_values(&.raw)
          rescue RequestData::PayloadTooLarge
            return api_error(413, "the request body is too large")
          rescue JSON::ParseException | RequestData::BadRequest
            return api_error(400, "body must be json")
          end
          mode = json_string(body, "mode")
          unless mode && {"in_place", "new"}.includes?(mode)
            return api_error(422, "mode must be in_place or new")
          end
          begin
            host = body["host"]?
            host_id = host_ref(host.as?(Int64).try(&.to_s) || host.as?(String))
            job_id = BK::Service.restore(backup_id, mode, json_string(body, "confirm"), json_string(body, "as"), actor(context), host_id, json_string(body, "address").try(&.strip))
            context.response.status_code = 202
            {job_id: job_id}.to_json
          rescue ex : BK::Error | ::Hotdish::VMs::Error | ::Hotdish::Keys::Error
            api_error(status_for(ex), ex.message || "restore didn't start")
          end
        end

        alias BK = ::Hotdish::Backups
        alias Presenter = ::Hotdish::Web::Presenters::BackupsPresenter

        private def delete_backup(backup : BK::Backup, actor : ::Hotdish::Audit::Actor) : Int64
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

        private def missing_text(readiness : Presenter::Readiness) : String
          missing = [] of String
          missing << "S3 isn't set up" unless readiness.s3
          missing << "the backup key is missing" unless readiness.key
          "Backups can't run: #{missing.join(" and ")}."
        end

        private def backup_json(backup : BK::Backup) : NamedTuple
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
            restore_bytes: earlier.sum(0_i64, &.total_bytes) + backup.total_bytes,
          }
        end

        private def not_found : String
          ErrorPages.not_found(context)
        end

        private def refuse_token : String
          context.response.status_code = 403
          context.response.content_type = "text/plain"
          "the backup key can only be downloaded from a signed-in browser session"
        end

        private def api_error(status : Int32, message : String) : String
          context.response.status_code = status
          context.response.content_type = "application/json"
          {error: message}.to_json
        end

        private def status_for(error : Exception) : Int32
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
