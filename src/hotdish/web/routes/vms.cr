require "kemal"
require "json"
require "uri"
require "../helpers"
require "../presenters/params"
require "../presenters/records"
require "../presenters/vm_page"
require "../presenters/job_text"
require "../presenters/vm_presenter"
require "../presenters/vm_events"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/delete_preview"
require "../presenters/setup_steps"
require "../presenters/vm_list"
require "../presenters/bulk_actions"
require "../presenters/placement_presenter"
require "../presenters/new_vm_sections"
require "../../vms/service"
require "../../vms/import"
require "../../vms/service/guest"
require "../../vms/service/resize"
require "../../vms/service/run_scripts"
require "../../vms/service/integrations"
require "../../vms/service/reinstall"
require "../../vms/move"
require "../../vms/service/password"
require "../../vms/service/setup"
require "../../vms/service/limits"
require "../../vms/service/config"
require "../../vms/restarts"
require "../../firewalls"

module Hotdish
  module Web
    module Routes
      module VMs
        extend Helpers

        Log = ::Log.for("web.vms")

        def self.draw : Nil
          get "/vms" do |env|
            index(env)
          end

          get "/vms/new" do |env|
            wanted = env.params.query["host"]?.try(&.strip).presence
            host_id = wanted.try { |value| VMPresenter.host_rows.find { |row| row.id.to_s == value || row.name == value }.try(&.id) }
            new_page(env, CreateForm.defaults.copy_with(name: Hotdish::VMs::NameIdeas.suggest, host_id: host_id))
          end

          get "/vms/new/name" do |env|
            env.response.content_type = "text/plain"
            env.response.headers["Cache-Control"] = "no-store"
            Hotdish::VMs::NameIdeas.suggest
          end

          post "/vms" do |env|
            create(env)
          end

          post "/vms/bulk" do |env|
            bulk(env)
          end

          post "/api/v1/vms/bulk" do |env|
            api_bulk(env)
          end

          get "/vms/:name" do |env|
            show(env)
          end

          get "/vms/:name/:tab" do |env|
            show(env)
          end

          get "/vms/:name/settings/:section" do |env|
            show(env)
          end

          post "/vms/:name/start" do |env|
            power(env, "start")
          end

          post "/vms/:name/stop" do |env|
            power(env, "stop")
          end

          post "/vms/:name/force-off" do |env|
            power(env, "force-off")
          end

          post "/vms/:name/reboot" do |env|
            power(env, "reboot")
          end

          post "/vms/:name/protect" do |env|
            protect(env)
          end

          post "/vms/:name/notes" do |env|
            notes(env)
          end

          post "/vms/:name/resize" do |env|
            resize(env)
          end

          post "/vms/:name/ip" do |env|
            change_ip(env)
          end

          post "/vms/:name/ips" do |env|
            add_ip(env)
          end

          post "/vms/:name/ips/remove" do |env|
            remove_ip(env)
          end

          post "/vms/:name/run" do |env|
            run(env)
          end

          post "/vms/:name/run-scripts" do |env|
            run_scripts(env)
          end

          post "/vms/:name/integrations/:integration/install" do |env|
            integration(env, install: true)
          end

          post "/vms/:name/integrations/:integration/remove" do |env|
            integration(env, install: false)
          end

          post "/vms/:name/firewalls" do |env|
            firewalls(env)
          end

          post "/vms/:name/firewalls/retry" do |env|
            retry_firewalls(env)
          end

          post "/vms/:name/ssh-keys/:key_id/push" do |env|
            ssh_key(env, true)
          end

          post "/vms/:name/ssh-keys/:key_id/revoke" do |env|
            ssh_key(env, false)
          end

          post "/vms/:name/password" do |env|
            reset_password(env)
          end

          post "/vms/:name/password/remove" do |env|
            remove_password(env)
          end

          post "/vms/:name/delete" do |env|
            delete(env)
          end

          post "/vms/:name/cleanup" do |env|
            cleanup(env)
          end

          post "/vms/:name/reinstall" do |env|
            reinstall(env)
          end

          get "/vms/:name/move" do |env|
            move_page(env)
          end

          post "/vms/:name/move" do |env|
            move(env)
          end

          get "/api/v1/vms/:name/move" do |env|
            Api.vm(env) do |vm|
              {vm: vm.name, host_id: vm.host_id, host: Hotdish::VMs::Move.host_name(vm.host_id), destinations: Hotdish::VMs::Move.destinations(vm)}.to_json
            end
          end

          get "/api/v1/vms/:name/move/check" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_form(env.params.query)
              host_id = Params.existing_host_id(fields)
              probe = Params.bool(Params.text(fields, "probe"), true)
              {plan: Hotdish::VMs::Move.check(vm, host_id, Params.text(fields, "address"), probe)}.to_json
            end
          end

          post "/api/v1/vms/:name/move" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              host_id = Params.existing_host_id(fields)
              force_off = Params.bool(Params.text(fields, "force_off"), false)
              by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
              job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(env), by_hand)
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/vms/:name/config" do |env|
            change_config(env)
          end

          post "/vms/:name/dns" do |env|
            set_dns(env)
          end

          post "/vms/:name/restart" do |env|
            restart_now(env)
          end

          post "/vms/:name/restart/schedule" do |env|
            schedule_restart(env)
          end

          post "/vms/:name/restart/cancel" do |env|
            cancel_restart(env)
          end

          get "/api/v1/vms/:name/events" do |env|
            Api.vm(env) do |vm|
              from, to = VmEvents.window(env.params.query["from"]?, env.params.query["to"]?)
              {events: VmEvents.for(vm, from, to)}.to_json
            rescue error : VmEvents::SpanError
              Api.fail(env, 400, error.message.to_s)
            end
          end

          get "/api/v1/vms/:name/config" do |env|
            Api.vm(env) { |vm| config_json(vm, Hotdish::VMs::Service.config(vm)).to_json }
          end

          post "/api/v1/vms/:name/config" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(env), Params.flag(fields, "return_memory"))
              config_json(vm, result.config).merge({ok: true, notes: result.notes}).to_json
            end
          end

          post "/api/v1/vms/:name/dns" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              job_id = Hotdish::VMs::Service.set_dns(vm, Params.words(fields, "dns"), actor(env))
              {ok: true, job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/restart" do |env|
            Api.vm(env) do |vm|
              if at = Params.restart_at(Params.from_request(env))
                scheduled = Hotdish::VMs::Restarts.schedule(vm, at, actor(env))
                {ok: true, restart: scheduled}.to_json
              else
                {ok: true, job_id: Hotdish::VMs::Service.restart(vm, actor(env))}.to_json
              end
            end
          end

          post "/api/v1/vms/:name/restart/cancel" do |env|
            Api.vm(env) do |vm|
              Hotdish::VMs::Restarts.cancel(vm, actor(env))
              {ok: true}.to_json
            end
          end

          post "/vms/:name/features" do |env|
            enable_features(env)
          end

          post "/vms/:name/limits" do |env|
            set_limits(env)
          end

          get "/api/v1/vms" do |env|
            Api.call(env) { {vms: VMPresenter.rows(Hotdish::VMs::Repo.all).map { |row| VMPresenter.json(row) }}.to_json }
          end

          get "/api/v1/os" do |env|
            Api.call(env) { {os: VMPresenter.os_json}.to_json }
          end

          get "/api/v1/vms/placement" do |env|
            Api.call(env) do
              env.response.headers["Cache-Control"] = "no-store"
              fields = Params.from_form(env.params.query)
              PlacementPresenter.from_fields(fields, VMPresenter.host_rows).to_json
            end
          end

          get "/api/v1/vms/:name" do |env|
            Api.vm(env) { |vm| {vm: vm_json(vm)}.to_json }
          end

          post "/api/v1/vms" do |env|
            Api.call(env) do
              fields = Params.from_request(env)
              choice = Params.password_choice(fields)
              vm, job_id = Hotdish::VMs::Service.create(Params.create(fields, choice), actor(env))
              env.response.status_code = 201
              if generated = choice.generated
                env.response.headers["Cache-Control"] = "no-store"
                {job_id: job_id, vm: vm_json(vm), password: generated}.to_json
              else
                {job_id: job_id, vm: vm_json(vm)}.to_json
              end
            end
          end

          post "/api/v1/vms/:name/start" do |env|
            api_power(env, "start")
          end

          post "/api/v1/vms/:name/stop" do |env|
            api_power(env, "stop")
          end

          post "/api/v1/vms/:name/force-off" do |env|
            api_power(env, "force-off")
          end

          post "/api/v1/vms/:name/reboot" do |env|
            api_power(env, "reboot")
          end

          post "/api/v1/vms/:name/resize" do |env|
            Api.vm(env) do |vm|
              change = Params.resize(Params.from_request(env))
              job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(env))
              {ok: true, job_id: job_id, vm: vm_json(vm)}.to_json
            end
          end

          post "/api/v1/vms/:name/ip" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(env), Params.family(fields))
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/ips" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              job_id = Hotdish::VMs::Service.add_ip(vm, Params.address(fields), actor(env), Params.family(fields))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/ips/remove" do |env|
            Api.vm(env) do |vm|
              address = Params.text(Params.from_request(env), "address") || raise Hotdish::VMs::ValidationError.new("say which address to remove")
              job_id = Hotdish::VMs::Service.remove_ip(vm, address, actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/exec" do |env|
            Api.vm(env) do |vm|
              command = Params.command(Params.from_request(env))
              result = Hotdish::VMs::Service.run_command(vm, command, actor(env))
              {exit_code: result.exit_code, stdout: result.stdout, stderr: result.stderr, timed_out: result.timed_out}.to_json
            end
          end

          get "/api/v1/vms/:name/integrations" do |env|
            Api.vm(env) do |vm|
              {integrations: Hotdish::GuestIntegrations.rows(vm).map { |row| VMPresenter.integration_json(row) }}.to_json
            end
          end

          post "/api/v1/vms/:name/integrations/:integration/install" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Service.install_integration(vm, env.params.url["integration"], actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/integrations/:integration/remove" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Service.remove_integration(vm, env.params.url["integration"], actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/run-scripts" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Service.run_scripts(vm, Params.script_ids(Params.from_request(env)), actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          get "/api/v1/vms/:name/delete-preview" do |env|
            Api.vm(env) do |vm|
              host_name = Hotdish::Hosts.get?(vm.host_id).try(&.name) || "its host"
              Hotdish::Web::DeletePreview.build(vm, host_name).to_json
            end
          end

          post "/api/v1/vms/:name/delete" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_request(env)), actor(env))
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/cleanup" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_request(env)), actor(env))
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/reinstall" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              job_id = Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          get "/api/v1/vms/:name/limits" do |env|
            Api.vm(env) { |vm| {limits: Hotdish::VMs::Service.limits(vm)}.to_json }
          end

          post "/api/v1/vms/:name/limits" do |env|
            Api.vm(env) do |vm|
              limits = Params.limits(Params.from_request(env), Hotdish::VMs::Service.limits(vm))
              {ok: true, limits: Hotdish::VMs::Service.set_limits(vm, limits, actor(env))}.to_json
            end
          end

          get "/api/v1/vms/:name/features" do |env|
            Api.vm(env) { |vm| {features: Hotdish::VMs::Service.features(vm)}.to_json }
          end

          post "/api/v1/vms/:name/features" do |env|
            Api.vm(env) do |vm|
              features = Hotdish::VMs::Service.enable_features(vm, actor(env))
              {ok: true, features: features, restart_needed: features.pending_restart}.to_json
            end
          end

          post "/api/v1/vms/:name/protect" do |env|
            Api.vm(env) do |vm|
              fields = Params.from_request(env)
              on = Params.bool(Params.text(fields, "protected"), true)
              Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name", "typed_name"), actor(env))
              {ok: true, vm: vm_json(vm)}.to_json
            end
          end

          post "/api/v1/vms/:name/notes" do |env|
            Api.vm(env) do |vm|
              value = Params.from_request(env)["notes"]?
              Hotdish::VMs::Service.update_notes(vm, value.is_a?(String) ? value : "", actor(env))
              {ok: true, vm: vm_json(vm)}.to_json
            end
          end

          get "/api/v1/vms/:name/firewalls" do |env|
            Api.vm(env) { |vm| firewalls_json(vm).to_json }
          end

          post "/api/v1/vms/:name/firewalls" do |env|
            Api.vm(env) do |vm|
              job_id = Hotdish::Firewalls::Service.assign(vm, Params.firewall_ids(Params.from_request(env)), actor(env))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/ssh-keys/:key_id/push" do |env|
            api_ssh_key(env, true)
          end

          post "/api/v1/vms/:name/ssh-keys/:key_id/revoke" do |env|
            api_ssh_key(env, false)
          end

          post "/api/v1/vms/:name/password" do |env|
            Api.vm(env) do |vm|
              choice = Params.password_choice(Params.from_request(env))
              Hotdish::VMs::Service.reset_password(vm, choice.password, choice.password_hash, actor(env), !choice.generated.nil?)
              if generated = choice.generated
                env.response.headers["Cache-Control"] = "no-store"
                {ok: true, password: generated}.to_json
              else
                {ok: true}.to_json
              end
            end
          end

          post "/api/v1/vms/:name/password/remove" do |env|
            Api.vm(env) do |vm|
              Hotdish::VMs::Service.remove_password(vm, actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.vm_json(vm : Hotdish::VMs::VM) : NamedTuple
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          VMPresenter.json(VMPresenter.rows([current]).first)
        end

        def self.firewalls_json(vm : Hotdish::VMs::VM) : NamedTuple
          status, error = Hotdish::Firewalls::Service.status(vm.id)
          {
            firewalls: Hotdish::Firewalls::Repo.for_vm(vm.id).map { |firewall| {id: firewall.id, name: firewall.name} },
            status:    status.to_s.downcase,
            error:     error,
            rules:     Hotdish::Firewalls::Repo.desired(vm.id),
          }
        end

        def self.api_power(env : HTTP::Server::Context, action : String) : String
          Api.vm(env) do |vm|
            run_power(vm, action, env)
            {ok: true, vm: vm_json(vm)}.to_json
          end
        end

        def self.api_ssh_key(env : HTTP::Server::Context, push : Bool) : String
          Api.vm(env) do |vm|
            key_id = env.params.url["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{env.params.url["key_id"]} isn't an SSH key id")
            if push
              Hotdish::VMs::Service.push_ssh_key(vm, key_id, actor(env))
            else
              Hotdish::VMs::Service.revoke_ssh_key(vm, key_id, actor(env))
            end
            {ok: true}.to_json
          end
        end

        def self.run_power(vm : Hotdish::VMs::VM, action : String, env : HTTP::Server::Context) : Nil
          case action
          when "start"     then Hotdish::VMs::Service.start(vm, actor(env))
          when "stop"      then Hotdish::VMs::Service.stop(vm, actor(env))
          when "force-off" then Hotdish::VMs::Service.force_off(vm, actor(env))
          when "reboot"    then Hotdish::VMs::Service.reboot(vm, actor(env))
          end
        end

        def self.back_path(env : HTTP::Server::Context, vm : Hotdish::VMs::VM) : String
          VMPresenter.tab_path(vm.name, env.params.body["tab"]?, env.params.body["section"]?)
        end

        def self.vm_not_found(env : HTTP::Server::Context, name : String) : String
          Pages.not_found(env, "vms", "VM not found", "No VM is named #{name}.", "/vms", "Back to VMs")
        end

        def self.with_vm(env : HTTP::Server::Context, & : Hotdish::VMs::VM -> String) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(env, name) unless vm
          begin
            yield vm
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "#{vm.name}: #{error.message}" }
            redirect_with(env, back_path(env, vm), "error", VMPresenter.sentence(error.message))
          end
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "VMs"
          nav = "vms"
          hosts = VMPresenter.host_rows
          list = VmList::Params.from(env.params.query)
          os_labels = VMPresenter.os_labels
          now = Time.utc.to_unix
          all_rows = VMPresenter.rows(Hotdish::VMs::Repo.all)
          systems = VmList.systems(all_rows, os_labels)
          systems << list.system unless list.system.empty? || systems.includes?(list.system)
          counts = {
            "all"       => all_rows.size,
            "running"   => all_rows.count { |row| row.state == "running" },
            "stopped"   => all_rows.count { |row| row.state == "shut_off" },
            "attention" => all_rows.count(&.needs_attention?),
          }
          rows = VmList.sort(VmList.filter(all_rows, list, os_labels, now), list)
          filtered = list.filtered?
          since = Hotdish::VMs::Repo.state_changed_all
          failed_times = VmList.failed_at(rows.select(&.backup_failed).map(&.vm.id))
          step_notes = rows.select { |row| row.state == "provisioning" }.to_h { |row| {row.vm.id, SetupSteps.progress_for(row.vm, VmList.os_label(row, os_labels))} }
          left_alone = Hotdish::VMs::Import.ignored
          skipped = left_alone.map(&.uuid).to_set
          outside = hosts.flat_map do |host|
            report = Hotdish::VMs::Drift.last_report(host.id).try(&.[0])
            domains = report ? report.unknown_domains.reject { |domain| skipped.includes?(domain.uuid) } : [] of Hotdish::HostTypes::DomainInfo
            domains.map { |domain| {host, domain} }
          end
          host_names = hosts.to_h { |host| {host.id, host.name} }
          env.set "scripts", "js/vms.js js/vm_list.js"
          render "src/views/vms/index.ecr", "src/views/layout.ecr"
        end

        def self.bulk(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          back = VmList::Params.from(env.params.body).path
          begin
            outcome = BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(env))
            redirect_with(env, back, outcome.flash_kind, outcome.flash_text)
          rescue error : Hotdish::VMs::ValidationError
            redirect_with(env, back, "danger", VMPresenter.sentence(error.message))
          end
        end

        def self.api_bulk(env : HTTP::Server::Context) : String
          Api.call(env) do
            fields = Params.from_request(env)
            BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(env)).to_json
          end
        end

        def self.new_page(env : HTTP::Server::Context, form : CreateForm = CreateForm.defaults, errors : Array(String) = [] of String) : String
          title = "New VM"
          nav = "vms"
          hosts = VMPresenter.host_rows
          open_ids = hosts.select(&.accepts_new_vms).map(&.id).to_set
          images = Hotdish::VMs::Images.enabled
          saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          firewalls = Hotdish::Firewalls::Repo.all
          keys = Hotdish::SSHKeys.all
          free_addresses, ip_truncated = VMPresenter.free_addresses(nil)
          free_addresses = free_addresses.select { |free| open_ids.includes?(free.host_id) }
          private_choices = VMPresenter.private_choices.select { |choice| open_ids.includes?(choice.host_id) }
          placement = PlacementPresenter.for_form(form, hosts)
          env.set "scripts", "js/vms.js js/new_vm.js"
          render "src/views/vms/new.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          begin
            choice = Params.password_choice(fields)
            params = Params.create(fields, choice)
            vm, _job_id = Hotdish::VMs::Service.create(params, actor(env))
            if generated = choice.generated
              flash(env, "success", "Creating #{vm.name}.")
              return password_page(env, vm, generated, true, params.ssh_password)
            end
            redirect_with(env, VMPresenter.path(vm.name), "success", "Creating #{vm.name}.")
          rescue error : Hotdish::VMs::CapacityError
            env.response.status_code = 409
            new_page(env, CreateForm.from_fields(fields), error.reasons.map { |reason| VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM: #{error.message}" }
            env.response.status_code = Api.status_for(error)
            new_page(env, CreateForm.from_fields(fields), [VMPresenter.sentence(error.message)])
          end
        end

        def self.show(env : HTTP::Server::Context, error : String? = nil, agent_dead : Bool = false, forced_tab : String? = nil) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(env, name) unless vm
          section = env.params.url["section"]?
          tab = section ? "settings" : env.params.url["tab"]?
          unless forced_tab
            if target = VMPresenter.redirect_for(vm.name, tab, section, env.request.query_params)
              env.redirect(target, 301)
              return ""
            end
            unless VMPresenter.page_exists?(tab, section)
              return Pages.not_found(env, "vms", "Page not found", "#{vm.name} doesn't have that page.", VMPresenter.path(vm.name), "Back to #{vm.name}")
            end
          end
          page = VMPresenter.page(vm, forced_tab || tab || "overview", env.params.query["range"]? || "", env.params.query["month"]?, env.params.query["from"]?, env.params.query["to"]?, section)
          page.error = error
          page.agent_dead = agent_dead
          title = vm.name
          nav = "vms"
          env.set "scripts", "vendor/uplot/uPlot.iife.min.js js/charts.js js/vms.js js/system.js"
          env.set "scripts", "#{env.get("scripts")} js/setup_steps.js" if vm.provisioning? && page.active_job
          env.set "styles", "vendor/uplot/uPlot.min.css"
          render "src/views/vms/show.ecr", "src/views/layout.ecr"
        end

        def self.power(env : HTTP::Server::Context, action : String) : String
          with_vm(env) do |vm|
            run_power(vm, action, env)
            message = case action
                      when "start"     then "Starting #{vm.name}."
                      when "stop"      then "Shutting down #{vm.name}."
                      when "force-off" then "Forced #{vm.name} off."
                      else                  "Rebooting #{vm.name}."
                      end
            redirect_with(env, back_path(env, vm), "success", message)
          end
        end

        def self.protect(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name"), actor(env))
            redirect_with(env, back_path(env, vm), "success", on ? "#{vm.name} is protected. Stop, force off, reinstall, delete, restore in place and snapshot roll-back are blocked until you turn protection off." : "Protection is off on #{vm.name}. Everything protection blocked works on it again.")
          end
        end

        def self.notes(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            Hotdish::VMs::Service.update_notes(vm, env.params.body["notes"]? || "", actor(env))
            redirect_with(env, back_path(env, vm), "success", "Saved the notes for #{vm.name}.")
          end
        end

        def self.resize(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            change = Params.resize(Params.from_form(env.params.body))
            job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(env))
            if job_id
              redirect_with(env, "/jobs/#{job_id}", "success", "Resized #{vm.name}. Restarting it now.")
            else
              redirect_with(env, back_path(env, vm), "success", "Saved. The vCPU and RAM changes wait for #{vm.name} to restart. The top of the page lists what's waiting.")
            end
          end
        end

        def self.change_ip(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            begin
              fields = Params.from_form(env.params.body)
              job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(fields), actor(env), Params.family(fields))
              redirect_with(env, VMPresenter.path(vm.name), "success", "Changing the address of #{vm.name} (job #{job_id}).")
            rescue error : Hotdish::VMs::AgentDeadError
              env.response.status_code = 409
              show(env, VMPresenter.sentence(error.message), true, "network")
            end
          end
        end

        def self.add_ip(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            job_id = Hotdish::VMs::Service.add_ip(vm, Params.address(fields), actor(env), Params.family(fields))
            redirect_with(env, "/jobs/#{job_id}", "success", "Adding another address to #{vm.name}.")
          end
        end

        def self.remove_ip(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            address = Params.text(Params.from_form(env.params.body), "address") || raise Hotdish::VMs::ValidationError.new("say which address to remove")
            job_id = Hotdish::VMs::Service.remove_ip(vm, address, actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Removing #{address} from #{vm.name}.")
          end
        end

        def self.run(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            command = Params.command(Params.from_form(env.params.body))
            result = Hotdish::VMs::Service.run_command(vm, command, actor(env))
            redirect_with(env, VMPresenter.settings_path(vm.name, "setup", "run-command"), result.success? ? "success" : "warning", VMPresenter.run_summary(result))
          end
        end

        def self.run_scripts(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.run_scripts(vm, Params.script_ids(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Running scripts on #{vm.name}.")
          end
        end

        def self.integration(env : HTTP::Server::Context, install : Bool) : String
          with_vm(env) do |vm|
            id = env.params.url["integration"]
            title = Hotdish::GuestIntegrations.find!(id).title
            if install
              job_id = Hotdish::VMs::Service.install_integration(vm, id, actor(env))
              redirect_with(env, "/jobs/#{job_id}", "success", "Installing #{title} on #{vm.name}.")
            else
              job_id = Hotdish::VMs::Service.remove_integration(vm, id, actor(env))
              redirect_with(env, "/jobs/#{job_id}", "success", "Removing #{title} from #{vm.name}.")
            end
          end
        end

        def self.firewalls(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            ids = Params.firewall_ids(Params.from_form(env.params.body))
            job_id = Hotdish::Firewalls::Service.assign(vm, ids, actor(env))
            message = ids.empty? ? "Taking the firewall off #{vm.name} (job #{job_id})." : "Updating the firewall on #{vm.name} (job #{job_id})."
            redirect_with(env, VMPresenter.path(vm.name, "/network#firewall"), "success", message)
          end
        end

        def self.retry_firewalls(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::Firewalls::Service.retry(vm, actor(env))
            redirect_with(env, VMPresenter.path(vm.name, "/network#firewall"), "success", "Retrying the firewall on #{vm.name} (job #{job_id}).")
          end
        end

        def self.ssh_key(env : HTTP::Server::Context, push : Bool) : String
          with_vm(env) do |vm|
            key_id = env.params.url["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("#{env.params.url["key_id"]} isn't an SSH key id")
            key = Hotdish::SSHKeys.find?(key_id)
            label = key.try(&.name) || "the key"
            if push
              Hotdish::VMs::Service.push_ssh_key(vm, key_id, actor(env))
              redirect_with(env, back_path(env, vm), "success", "Added #{label} to the authorized keys on #{vm.name}.")
            else
              Hotdish::VMs::Service.revoke_ssh_key(vm, key_id, actor(env))
              redirect_with(env, back_path(env, vm), "success", "Removed #{label} from the authorized keys on #{vm.name}.")
            end
          end
        end

        def self.password_page(env : HTTP::Server::Context, vm : Hotdish::VMs::VM, password : String, creating : Bool, ssh_password : Bool) : String
          title = "Password for #{vm.name}"
          nav = "vms"
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          username = current.username.presence || "the VM's user"
          env.response.headers["Cache-Control"] = "no-store"
          env.set "scripts", "js/vms.js"
          render "src/views/vms/password.ecr", "src/views/layout.ecr"
        end

        def self.reset_password(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            choice = Params.password_choice(Params.from_form(env.params.body))
            Hotdish::VMs::Service.reset_password(vm, choice.password, choice.password_hash, actor(env), !choice.generated.nil?)
            if generated = choice.generated
              next password_page(env, vm, generated, false, Hotdish::VMs::Passwords.state(vm.id).ssh)
            end
            redirect_with(env, VMPresenter.settings_path(vm.name, "access", "password"), "success", "Changed the password on #{vm.name}.")
          end
        end

        def self.remove_password(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            Hotdish::VMs::Service.remove_password(vm, actor(env))
            redirect_with(env, VMPresenter.settings_path(vm.name, "access", "password"), "success", "Removed the password on #{vm.name}. SSH keys are the only way in now.")
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Deleting #{vm.name}.")
          end
        end

        def self.reinstall(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            Hotdish::VMs::Service.reinstall(vm, Params.reinstall(fields), Params.confirm_name(fields), actor(env))
            redirect_with(env, VMPresenter.path(vm.name), "success", "Reinstalling #{vm.name}.")
          end
        end

        def self.move_page(env : HTTP::Server::Context) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(env, name) unless vm
          title = "Move #{vm.name}"
          nav = "vms"
          source_name = Hotdish::VMs::Move.host_name(vm.host_id) || "unknown"
          destinations = Hotdish::VMs::Move.destinations(vm)
          plan = nil
          check_error = nil
          selected_id = env.params.query["to"]?.try(&.to_i64?)
          if host_id = selected_id
            begin
              plan = Hotdish::VMs::Move.check(vm, host_id, env.params.query["address"]?.presence)
            rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
              check_error = VMPresenter.sentence(error.message)
            end
          end
          env.set "scripts", "js/vms.js"
          render "src/views/vms/move.ecr", "src/views/layout.ecr"
        end

        def self.move(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(env), by_hand)
            redirect_with(env, "/jobs/#{job_id}", "success", "Moving #{vm.name}. It stays off until it starts on the new host.")
          end
        end

        def self.set_limits(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            limits = Params.limits(Params.from_form(env.params.body), Hotdish::VMs::Service.limits(vm))
            Hotdish::VMs::Service.set_limits(vm, limits, actor(env))
            message = limits.none? ? "#{vm.name} has no speed limits now." : "Saved. Speed limits are in effect on #{vm.name}."
            redirect_with(env, VMPresenter.settings_path(vm.name, "resources", "speed-limits"), "success", message)
          end
        end

        def self.enable_features(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            features = Hotdish::VMs::Service.enable_features(vm, actor(env))
            message = if features.pending_restart
                        "Saved. The new features apply the next time #{vm.name} is fully stopped and started. A reboot doesn't count, so use Stop, then Start."
                      elsif features.running
                        "Saved. #{vm.name} is already running with the new features."
                      else
                        "Saved. #{vm.name} picks up the new features when it starts."
                      end
            redirect_with(env, VMPresenter.settings_path(vm.name, "setup", "vm-setup"), "success", message)
          end
        end

        def self.config_json(vm : Hotdish::VMs::VM, config : HostTypes::VmConfig)
          pending = Hotdish::VMs::Pending.record(vm, config)
          addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
          dns = Hotdish::VMs::VmDns.for(vm.id)
          {
            config:  config,
            pending: {changes: pending.changes, checked_at: pending.checked_at},
            restart: Hotdish::VMs::Restarts.find?(vm.id),
            dns:     {override: dns, servers: Hotdish::VMs::VmDns.effective(addresses, dns)},
          }
        end

        def self.change_config(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            result = Hotdish::VMs::Service.change_config(vm, Params.text(fields, "cpu_mode"), Params.flag(fields, "watchdog"), Params.flag(fields, "autostart"), actor(env), Params.flag(fields, "return_memory"))
            message = result.pending.waiting? ? "Saved. The changes wait for #{vm.name} to restart. The top of the page lists what's waiting." : "Saved."
            message = ([message] + result.notes.map { |note| VMPresenter.sentence(note) }).join(" ")
            redirect_with(env, VMPresenter.settings_path(vm.name, "setup", "vm-config"), result.notes.empty? ? "success" : "warning", message)
          end
        end

        def self.set_dns(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            entries = Params.bool(Params.text(fields, "use_range"), false) ? [] of String : Params.words(fields, "dns")
            job_id = Hotdish::VMs::Service.set_dns(vm, entries, actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Changing the DNS servers on #{vm.name}.")
          end
        end

        def self.restart_now(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.restart(vm, actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Restarting #{vm.name}.")
          end
        end

        def self.schedule_restart(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            at = VMPresenter.parse_datetime(Params.text(Params.from_form(env.params.body), "at"))
            scheduled = Hotdish::VMs::Restarts.schedule(vm, at, actor(env))
            redirect_with(env, back_path(env, vm), "success", "Scheduled a restart of #{vm.name} for #{timestamp(scheduled.run_at)}.")
          end
        end

        def self.cancel_restart(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            Hotdish::VMs::Restarts.cancel(vm, actor(env))
            redirect_with(env, back_path(env, vm), "success", "Cancelled the scheduled restart of #{vm.name}.")
          end
        end

        def self.cleanup(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Cleaning up #{vm.name}.")
          end
        end
      end
    end
  end
end
