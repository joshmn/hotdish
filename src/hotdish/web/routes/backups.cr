require "json"
require "uri"
require "../helpers"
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
            deleted = Presenter.deleted_groups
            env.set "scripts", "js/backups.js"
            render "src/views/backups/index.ecr", "src/views/layout.ecr"
          end

          get "/backups/usage" do |env|
            title = "Backup storage"
            nav = "backups"
            usage = ::Hotdish::Web::BackupUsage.build
            destination = Presenter.destination
            render "src/views/backups/usage.ecr", "src/views/layout.ecr"
          end

          get "/backups/:id/restore" do |env|
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            next not_found(env) unless backup && backup.restorable?
            if (vm_id = backup.vm_id) && (vm = ::Hotdish::VMs::Repo.find?(vm_id))
              env.redirect("#{Presenter.vm_tab_path(vm.name)}?restore=#{backup.id}#restore")
              next ""
            end
            title = "Restore #{backup.vm_name}"
            nav = "backups"
            panel = Presenter.panel_for(backup).copy_with(return_to: "/backups/#{backup.id}/restore")
            env.set "scripts", "js/vms.js js/backups.js"
            render "src/views/backups/restore.ecr", "src/views/layout.ecr"
          end

          get "/api/v1/backups/:id/restore-estimate" do |env|
            env.response.content_type = "application/json"
            backup = env.params.url["id"].to_i64?.try { |id| BK::Store.backup(id) }
            next api_error(env, 404, "no such backup") unless backup && backup.restorable?
            host_id = begin
              host_ref(env.params.query["host"]?) || backup.host_id
            rescue ex : BK::Error
              next api_error(env, status_for(ex), ex.message || "no such host")
            end
            chain = Presenter.chain_infos([backup])[backup.id]?
            bytes = chain.try(&.restore_bytes) || backup.total_bytes
            estimate = Presenter.restore_estimate(host_id, bytes)
            {bytes: bytes, host_id: host_id, low_seconds: estimate.low, high_seconds: estimate.high, text: estimate.text, samples: estimate.samples, measured: estimate.measured?}.to_json
          end

          get "/backups/vms/:name" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            env.redirect(Presenter.schedule_anchor(vm.name), 301)
            ""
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
            back = "#{Presenter.vm_tab_path(vm.name)}#drills"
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
            back = Presenter.schedule_anchor(vm.name)
            form = env.params.body
            begin
              BK::Service.save_schedule(schedule_from_form(form, BK::Service.schedule(vm.id)), actor(env))
              redirect_with(env, back, "success", "Schedule saved.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The schedule wasn't saved"))
            end
          end

          post "/backups/vms/:name/schedule/defaults" do |env|
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next not_found(env) unless vm
            back = safe_return(env.params.body["return"]?, Presenter.schedule_anchor(vm.name))
            begin
              BK::Service.use_defaults(vm.id, actor(env))
              redirect_with(env, back, "success", "#{vm.name} uses the backup defaults again.")
            rescue ex : BK::Error
              redirect_with(env, back, "danger", Presenter.sentence(ex.message, "The schedule wasn't saved"))
            end
          end

          get "/api/v1/vms/:name/backups/schedule" do |env|
            env.response.content_type = "application/json"
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next api_error(env, 404, "no vm named #{env.params.url["name"]}") unless vm
            {schedule: schedule_json(BK::Service.schedule(vm.id))}.to_json
          end

          put "/api/v1/vms/:name/backups/schedule" do |env|
            env.response.content_type = "application/json"
            vm = ::Hotdish::VMs::Repo.find_by_name?(env.params.url["name"])
            next api_error(env, 404, "no vm named #{env.params.url["name"]}") unless vm
            body = begin
              env.params.json
            rescue JSON::ParseException | Kemal::Exceptions::BadRequest
              next api_error(env, 400, "body must be json")
            end
            begin
              schedule = schedule_from_json(body, BK::Service.schedule(vm.id))
              {schedule: schedule_json(BK::Service.save_schedule(schedule, actor(env)))}.to_json
            rescue ex : BK::Error
              api_error(env, status_for(ex), ex.message || "the schedule wasn't saved")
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
              host_id = mode == "in_place" ? nil : host_ref(form["host_id"]?)
              address = mode == "in_place" ? nil : form_address(form)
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
            next refuse_token(env) if env.current_user.try(&.api_token?)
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
            next refuse_token(env) if env.current_user.try(&.api_token?)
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
              schedule: schedule_json(schedule),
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
            restore_bytes: earlier.sum(0_i64, &.total_bytes) + backup.total_bytes,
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

        GROUP_FIELDS = {
          "timing"     => ["frequency", "hour", "weekday"],
          "retention"  => ["keep_daily", "keep_weekly", "keep_monthly", "max_age_days"],
          "size_limit" => ["max_size_gb"],
          "full_every" => ["full_every_days"],
        }

        NULLABLE = {"max_age_days", "max_size_gb", "full_every_days"}

        FIELD_LABELS = {
          "max_age_days"        => "age limit has to be a number of days, or blank for no limit",
          "max_size_gb"         => "space limit has to be a number of GB, or blank for no limit",
          "hour"                => "hour has to be a whole number from 0 to 23",
          "weekday"             => "day of the week has to be picked from the list",
          "keep_daily"          => "daily backups to keep has to be a whole number",
          "keep_weekly"         => "weekly backups to keep has to be a whole number",
          "keep_monthly"        => "monthly backups to keep has to be a whole number",
          "drill_interval_days" => "days between restore drills has to be a whole number",
        }

        def self.schedule_from_form(form : HTTP::Params, current : BK::Schedule) : BK::Schedule
          custom = ->(group : String) do
            case form[group]?
            when "defaults" then false
            when "custom"   then true
            else                 GROUP_FIELDS[group].any? { |key| form.has_key?(key) } ? true : !current.uses_defaults?(group)
            end
          end
          schedule = current.copy_with(
            frequency: form["frequency"]? || current.frequency,
            hour: int(form, "hour", current.hour),
            weekday: int(form, "weekday", current.weekday),
            keep_daily: int(form, "keep_daily", current.keep_daily),
            keep_weekly: int(form, "keep_weekly", current.keep_weekly),
            keep_monthly: int(form, "keep_monthly", current.keep_monthly),
            max_age_days: form.has_key?("max_age_days") ? blank_int(form["max_age_days"], "max_age_days") : current.max_age_days,
            max_size_gb: form.has_key?("max_size_gb") ? blank_int(form["max_size_gb"], "max_size_gb") : current.max_size_gb,
            drill_interval_days: int(form, "drill_interval_days", current.drill_interval_days),
            custom_timing: custom.call("timing"),
            custom_retention: custom.call("retention"),
            custom_size: custom.call("size_limit"),
          )
          full_every = form["full_every"]? == "defaults" ? nil : full_every_field(form)
          full_every = current.full_every_days if full_every == BK::Service::KEEP_FULL_EVERY
          if form["full_every"]? == "custom" && full_every.nil?
            raise BK::ValidationError.new("enter the number of days between full backups, or switch to Use defaults")
          end
          schedule.copy_with(full_every_days: full_every)
        end

        def self.blank_int(raw : String, key : String) : Int32?
          text = raw.strip
          return nil if text.empty?
          text.to_i? || raise BK::ValidationError.new(FIELD_LABELS[key]? || "#{key} has to be a whole number")
        end

        def self.schedule_from_json(body : Hash, current : BK::Schedule) : BK::Schedule
          defaults = {} of String => Bool
          case marks = body["uses_defaults"]?
          when Bool
            GROUP_FIELDS.each_key { |group| defaults[group] = marks }
          when Hash
            marks.each do |group, value|
              raise BK::ValidationError.new("uses_defaults accepts only #{GROUP_FIELDS.keys.join(", ")}") unless GROUP_FIELDS.has_key?(group)
              raw = value.is_a?(JSON::Any) ? value.raw : value
              raise BK::ValidationError.new("uses_defaults.#{group} has to be true or false") unless raw.is_a?(Bool)
              defaults[group] = raw
            end
          when Nil
          else
            raise BK::ValidationError.new("uses_defaults has to be true, false, or an object like {\"retention\": true}")
          end
          GROUP_FIELDS.each do |group, keys|
            sent = keys.select { |key| body.has_key?(key) }
            if defaults[group]? == true && !sent.empty?
              raise BK::ValidationError.new("#{group} is set to use the defaults, so #{sent.join(", ")} can't be set with it")
            end
          end
          custom = ->(group : String) do
            mark = defaults[group]?
            if mark.nil?
              GROUP_FIELDS[group].any? { |key| body.has_key?(key) } ? true : !current.uses_defaults?(group)
            else
              !mark
            end
          end
          frequency = body.has_key?("frequency") ? (body["frequency"].as?(String) || raise BK::ValidationError.new("frequency must be daily, weekly or off")) : current.frequency
          schedule = current.copy_with(
            frequency: frequency,
            hour: json_int(body, "hour") || current.hour,
            weekday: json_int(body, "weekday") || current.weekday,
            keep_daily: json_int(body, "keep_daily") || current.keep_daily,
            keep_weekly: json_int(body, "keep_weekly") || current.keep_weekly,
            keep_monthly: json_int(body, "keep_monthly") || current.keep_monthly,
            max_age_days: body.has_key?("max_age_days") ? json_int(body, "max_age_days") : current.max_age_days,
            max_size_gb: body.has_key?("max_size_gb") ? json_int(body, "max_size_gb") : current.max_size_gb,
            drill_interval_days: json_int(body, "drill_interval_days") || current.drill_interval_days,
            custom_timing: custom.call("timing"),
            custom_retention: custom.call("retention"),
            custom_size: custom.call("size_limit"),
          )
          full_every = if custom.call("full_every")
                         body.has_key?("full_every_days") ? json_int(body, "full_every_days") : (current.full_every_days || current.full_every)
                       end
          schedule.copy_with(full_every_days: full_every)
        end

        def self.json_int(body : Hash, key : String) : Int32?
          value = body[key]?
          case value
          when Nil then nil
          when Int64
            raise BK::ValidationError.new("#{key} is out of range") unless Int32::MIN <= value <= Int32::MAX
            value.to_i32
          else raise BK::ValidationError.new("#{key} has to be a whole number#{NULLABLE.includes?(key) ? " or null" : ""}")
          end
        end

        def self.schedule_json(schedule : BK::Schedule)
          json = {
            "vm_id"               => schedule.vm_id,
            "frequency"           => schedule.frequency,
            "hour"                => schedule.hour,
            "weekday"             => schedule.weekday,
            "keep_daily"          => schedule.keep_daily,
            "keep_weekly"         => schedule.keep_weekly,
            "keep_monthly"        => schedule.keep_monthly,
            "max_age_days"        => schedule.max_age_days,
            "max_size_gb"         => schedule.max_size_gb,
            "full_every"          => schedule.full_every,
            "drill_interval_days" => schedule.drill_interval_days,
            "uses_defaults"       => schedule.uses_defaults,
          } of String => Int32 | Int64 | String | Nil | Hash(String, Bool)
          schedule.full_every_days.try { |days| json["full_every_days"] = days }
          json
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
          raw = form[key]?
          return default if raw.nil?
          blank_int(raw, key) || default
        end

        def self.safe_return(path : String?, fallback : String = "/backups") : String
          return fallback unless path
          return fallback if path.starts_with?("//") || path.includes?('\\') || path.includes?("://")
          path.starts_with?("/backups") || path.starts_with?("/vms/") ? path : fallback
        end

        def self.not_found(env : HTTP::Server::Context) : String
          ErrorPages.not_found(env)
        end

        def self.refuse_token(env : HTTP::Server::Context) : String
          env.response.status_code = 403
          env.response.content_type = "text/plain"
          "the backup key can only be downloaded from a signed-in browser session"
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
