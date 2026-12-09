require "kemal"
require "json"
require "../helpers"
require "../error_pages"
require "../auth_handler"
require "../../remote/enrollment"
require "../../remote/controller"
require "../../host_hardening"
require "../../remote/installer"
require "../../remote/move"
require "../../remote/panel_move"
require "../../remote/join"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/host_presenter"
require "../presenters/dashboard_presenter"
require "../../vms/ip_pool"
require "../../vms/intake"
require "../../vms/host_defaults"
require "../../realtime/host_shell"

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
          s3_prefix : String,
          cert_not_after : Int64? = nil,
          address : String? = nil,
          connected_from : String? = nil,
          needs_hardening : Bool = false,
          tailscale : Bool? = nil,
          choices_blocked : Bool = false,
          accepts_new_vms : Bool = true,
          return_memory : Bool = true,
          cpu_mode : String? = nil,
          cpu_model : String? = nil,
          os_name : String? = nil,
          kernel_running : String? = nil,
          kernel_installed : String? = nil,
          agent_build : String? = nil do
          def local? : Bool
            kind == "local"
          end

          def too_old? : Bool
            version = agent_version
            !local? && (flagged_outdated || (!version.nil? && !Remote.version_at_least?(version)))
          end

          def behind_panel? : Bool
            !local? && Remote.behind_panel?(agent_version)
          end

          def outdated? : Bool
            too_old? || behind_panel?
          end

          def different_build? : Bool
            !local? && Remote.different_build?(agent_version, agent_build)
          end

          def version_text : String
            return Hotdish.version_text if local?
            version = agent_version || return "-"
            Hotdish.version_text(version, agent_build || "")
          end

          def to_json_hash
            {
              id:              id,
              name:            name,
              kind:            kind,
              status:          status,
              agent_version:   agent_version,
              arch:            arch,
              last_seen_at:    last_seen_at,
              behind_events:   behind_events,
              vm_count:        vm_count,
              connected:       connected,
              outdated:        outdated?,
              too_old:         too_old?,
              hardened:        !needs_hardening,
              s3_custom:       s3_custom,
              accepts_new_vms: accepts_new_vms,
              return_memory:   return_memory,
              cpu_mode:        cpu_mode,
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

          get "/hosts/new" do |env|
            new_server(env)
          end

          get "/hosts/move" do |env|
            move_page(env)
          end

          post "/hosts/move" do |env|
            move(env)
          end

          get "/hosts/:id/panel-move" do |env|
            panel_move_page(env)
          end

          post "/hosts/:id/panel-move" do |env|
            start_panel_move(env)
          end

          post "/hosts/install" do |env|
            install_server(env)
          end

          post "/hosts/join" do |env|
            create_join(env)
          end

          get "/hosts/joins/:id" do |env|
            join_state(env)
          end

          post "/hosts/joins/:id/cancel" do |env|
            id = env.params.url["id"].to_i64?
            row = id ? Remote::Join.cancel(id, actor(env)) : nil
            next redirect_with(env, "/hosts", "error", "That join command is already gone.") unless row
            redirect_with(env, "/hosts", "success", "Cancelled the join command for #{row.label}. It can't be used any more.")
          end

          post "/api/v1/hosts/join" do |env|
            Api.call(env) do
              fields = Params.from_request(env)
              tailscale = Params.bool(Params.text(fields, "tailscale"), true)
              bridge = Params.bool(Params.text(fields, "create_bridge", "bridge"), false)
              created = begin
                make_join(env, Params.text(fields, "name"), tailscale, bridge)
              rescue error : Remote::Join::Error
                raise Hotdish::VMs::ValidationError.new(error.message || "couldn't create the join command")
              end
              env.response.status_code = 201
              created.to_json_hash.to_json
            end
          end

          post "/hosts/installs/:id/retry" do |env|
            retry_install(env)
          end

          post "/hosts/installs/:id/remove" do |env|
            id = env.params.url["id"].to_i64?
            pending = id ? Remote::Installer::Pending.find(id) : nil
            next redirect_with(env, "/hosts", "error", "That install is already gone.") unless pending
            Remote::Installer::Pending.delete(pending.id)
            Hotdish::Audit.record("host.install.remove", actor(env), target: pending.address)
            redirect_with(env, "/hosts", "success", "Removed the pending install for #{pending.label}.")
          end

          get "/hosts/:id" do |env|
            show(env)
          end

          get "/hosts/:id/:tab" do |env|
            show(env)
          end

          get "/hosts/:id/:tab/fresh" do |env|
            fresh_tab(env)
          end

          post "/hosts/:id/ips" do |env|
            add_ips(env)
          end

          post "/hosts/:id/ips/:address_id/remove" do |env|
            remove_ip(env)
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

          post "/hosts/:id/tailscale-ssh" do |env|
            tailscale_ssh(env)
          end

          post "/hosts/:id/vm-firewalls" do |env|
            vm_firewalls(env)
          end

          post "/hosts/:id/harden" do |env|
            harden(env, undo: false)
          end

          post "/hosts/:id/harden/undo" do |env|
            harden(env, undo: true)
          end

          post "/hosts/:id/hardening-choices" do |env|
            save_choices(env)
          end

          post "/hosts/:id/new-vms" do |env|
            save_new_vms(env)
          end

          post "/hosts/:id/vm-defaults" do |env|
            save_vm_defaults(env)
          end

          get "/api/v1/hosts" do |env|
            env.response.content_type = "application/json"
            {hosts: rows.map(&.to_json_hash)}.to_json
          end

          patch "/api/v1/hosts/:id" do |env|
            Api.call(env) do
              row = find_api(env) || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
              fields = Params.from_request(env)
              accepts = Params.text(fields, "accepts_new_vms")
              memory = Params.text(fields, "return_memory")
              cpu_given = fields.has_key?("cpu_mode")
              if accepts.nil? && memory.nil? && !cpu_given
                raise Hotdish::VMs::ValidationError.new("say what to change: accepts_new_vms or return_memory as true or false, or cpu_mode as host-model, host-passthrough or empty for the default")
              end
              accepts_value = accepts.try { |raw| Params.bool(raw, true) }
              memory_value = memory.try { |raw| Params.bool(raw, true) }
              cpu_mode = Params.text(fields, "cpu_mode").presence
              Hotdish::VMs::HostDefaults.check_cpu_mode!(cpu_mode) if cpu_given
              accepts_value.try { |value| Hotdish::VMs::Intake.set(row.id, value, actor(env)) }
              memory_value.try { |value| Hotdish::VMs::HostDefaults.set_return_memory(row.id, value, actor(env)) }
              Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, cpu_mode, actor(env)) if cpu_given
              updated = rows.find { |entry| entry.id == row.id } || row
              {host: updated.to_json_hash}.to_json
            end
          end

          post "/api/v1/hosts/:id/ips" do |env|
            Api.call(env) do
              row = find(env) || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
              before = Hotdish::VMs::IpPool.free_count(row.id)
              subnet_id = create_pool(row.id, Params.from_request(env), actor(env))
              env.response.status_code = 201
              {subnet_id: subnet_id, added: Hotdish::VMs::IpPool.free_count(row.id) - before}.to_json
            end
          end

          post "/api/v1/hosts/:id/ips/:address_id/remove" do |env|
            Api.call(env) do
              row = find(env) || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
              remove_address(row, env.params.url["address_id"]?.try(&.to_i64?), actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.rows : Array(Row)
          defaults = Hotdish::HostHardening::Policy.defaults
          Hotdish.db.reader.query_all(<<-SQL) do |rs|
            SELECT h.id, h.name, h.kind, h.status, h.agent_version, h.arch, h.last_seen_at, h.behind_events,
              (SELECT COUNT(*) FROM vms WHERE vms.host_id = h.id), h.outdated,
              (h.s3_access_key IS NOT NULL AND h.s3_secret_key IS NOT NULL), COALESCE(h.s3_prefix, ''), h.cert_not_after, h.address, h.connected_from,
              h.hardening_checks, h.tailscale, h.hardening_overrides, h.hardening_choices_ok, h.accepts_new_vms, h.return_memory, h.cpu_mode,
              h.cpu_model, h.os_name, h.kernel_running, h.kernel_installed, h.agent_build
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
            expires = rs.read(Int64?)
            address = rs.read(String?)
            connected_from = rs.read(String?)
            checks = rs.read(String?)
            tailscale = rs.read(Int64?).try { |value| value == 1 }
            overrides = Hotdish::HostHardening::Policy.parse_overrides(rs.read(String?))
            choices_ok = rs.read(Int64) == 1
            accepts = rs.read(Int64) != 0
            return_memory = rs.read(Int64) != 0
            cpu_mode = rs.read(String?).try { |mode| mode if HostTypes::CPU_MODES.includes?(mode) }
            cpu_model = rs.read(String?)
            os_name = rs.read(String?)
            kernel_running = rs.read(String?)
            kernel_installed = rs.read(String?)
            agent_build = rs.read(String?)
            choices = begin
              Hotdish::HostHardening::Policy.resolve(defaults, overrides, tailscale, kind == "local" ? Hotdish::HostHardening::Policy.agent_port_for_local : 0)
            rescue Hotdish::HostHardening::ChoiceError
              nil
            end
            needs_hardening = Hotdish::HostHardening::Checklist.needs_hardening?(checks, choices)
            blocked = kind == "remote" && !checks.nil? && !choices_ok && !choices.nil? && !choices.factory?
            status = "reconnecting" if kind == "remote" && status == "offline" && !flagged && Remote::Controller.reconnecting?(id)
            Row.new(id, name, kind, status, version, arch, seen, behind, vms, Remote::Controller.registry.remote?(id).try(&.online?) || false, flagged, custom, prefix, expires, address, connected_from, needs_hardening, tailscale, blocked, accepts, return_memory, cpu_mode, cpu_model, os_name, kernel_running, kernel_installed, agent_build)
          end
        end

        def self.panel_url(env : HTTP::Server::Context) : String
          configured = Settings.get("agent.public_url").to_s.strip
          return configured unless configured.empty?
          host = Remote.url_host(env.request.headers["Host"]? || "panel")
          _, port = Remote.split_address(Remote.listen_address)
          "https://#{host}:#{port}"
        end

        def self.back_path(env : HTTP::Server::Context, row : Row, tab : String = "settings") : String
          env.params.body["back"]? == "host" ? HostPresenter.path(row.id, tab) : "/hosts"
        end

        def self.show(env : HTTP::Server::Context, error : String? = nil) : String
          row = find(env)
          return Pages.not_found(env, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless row
          tab = env.params.url["tab"]?
          if target = HostPresenter.redirect_for(row.id, tab, env.request.query_params)
            env.redirect(target, 301)
            return ""
          end
          if tab && !HostPresenter.page_keys.includes?(tab)
            return Pages.not_found(env, "hosts", "Page not found", "#{row.name} doesn't have that page.", HostPresenter.path(row.id), "Back to #{row.name}")
          end
          host_page(env, row, error)
        end

        def self.fresh_tab(env : HTTP::Server::Context) : String
          row = find(env)
          tab = env.params.url["tab"]? || ""
          env.response.headers["Cache-Control"] = "no-store"
          unless row && HostPresenter::LIVE_TABS.includes?(tab)
            env.response.status_code = 404
            return ""
          end
          page = HostPresenter.page(row, tab, "", fresh: true)
          render "src/views/hosts/fresh.ecr"
        end

        def self.host_page(env : HTTP::Server::Context, row : Row, error : String? = nil) : String
          page = HostPresenter.page(row, env.params.url["tab"]? || "overview", env.params.query["range"]? || "", env.params.query["month"]?, env.params.query["from"]?, env.params.query["to"]?)
          page.error = error
          title = row.name
          nav = "hosts"
          panel_s3 = !Settings.string("s3.bucket").empty?
          min_version = Remote::MIN_AGENT_VERSION
          shell_offered = !row.local? || Realtime::HostShell.supported?(Hotdish::Hosts.get?(row.id))
          case page.tab
          when "overview"
            env.set "scripts", "js/dashboard.js"
          when "charts"
            env.set "scripts", "vendor/uplot/uPlot.iife.min.js js/charts.js js/monitoring.js"
            env.set "styles", "vendor/uplot/uPlot.min.css"
          when "storage"
            env.set "scripts", "js/hosts.js"
          when "security", "updates"
            env.set "scripts", "js/system.js js/hosts.js"
          when "settings"
            env.set "scripts", "js/system.js"
          when "isos"
            env.set "scripts", "js/isos.js"
          end
          render "src/views/hosts/show.ecr", "src/views/layout.ecr"
        end

        def self.create_pool(host_id : Int64, fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          Hotdish::VMs::IpPool.add_addresses(
            host_id,
            Params.text(fields, "addresses") || "",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns"),
            HostPresenter.provider_macs(fields),
            actor,
            Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
          )
        end

        def self.add_ips(env : HTTP::Server::Context) : String
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          fields = Params.from_form(env.params.body)
          begin
            before = Hotdish::VMs::IpPool.free_count(row.id)
            create_pool(row.id, fields, actor(env))
            added = Hotdish::VMs::IpPool.free_count(row.id) - before
            redirect_with(env, HostPresenter.path(row.id, "ips"), "success", "Added #{added} #{added == 1 ? "address" : "addresses"} to #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(env, "/system/network?host=#{row.id}", "error", VMPresenter.sentence(error.message))
          end
        end

        def self.remove_address(row : Row, address_id : Int64?, actor : Hotdish::Audit::Actor) : Nil
          id = address_id || raise Hotdish::VMs::ValidationError.new("that isn't a valid address id")
          owned = Hotdish.db.reader.query_one?("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.id = ? AND s.host_id = ?", id, row.id, as: Int64) || 0_i64
          raise Hotdish::VMs::NotFoundError.new("that address isn't on #{row.name}") if owned == 0
          Hotdish::VMs::IpPool.remove_address(id, actor)
        end

        def self.remove_ip(env : HTTP::Server::Context) : String
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          back = Params.text(Params.from_form(env.params.body), "back")
          back = HostPresenter.path(row.id, "ips") unless back && back.starts_with?("/system/network")
          begin
            remove_address(row, env.params.url["address_id"]?.try(&.to_i64?), actor(env))
            redirect_with(env, back, "success", "Removed the address from #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(env, back, "error", VMPresenter.sentence(error.message))
          end
        end

        def self.page(env : HTTP::Server::Context, error : String? = nil, name : String = "", new_token : String? = nil, new_name : String? = nil) : String
          title = "Hosts"
          nav = "hosts"
          hosts = rows
          installs = Remote::Installer::Pending.all
          joins = Remote::Join.pending
          command = new_token ? "hotdish agent enroll #{new_token} --panel #{panel_url(env)}" : nil
          min_version = Remote::MIN_AGENT_VERSION
          s3_global = !Settings.string("s3.bucket").empty?
          env.set "scripts", "js/system.js"
          render "src/views/hosts/index.ecr", "src/views/layout.ecr"
        end

        def self.new_server(env : HTTP::Server::Context, error : String? = nil, fields : Params::Fields = Params::Fields.new, via : String? = nil, created : Remote::Join::Created? = nil) : String
          title = "Add a host"
          nav = "hosts"
          via = via || (env.params.query["via"]? == "command" ? "command" : "ssh")
          env.set "scripts", created ? "js/system.js js/join.js" : "js/system.js"
          address = Remote::Installer::Request.field(fields, "address")
          port = Remote::Installer::Request.field(fields, "port").presence || "22"
          username = Remote::Installer::Request.field(fields, "username")
          name = Remote::Installer::Request.field(fields, "name")
          bridge = Remote::Installer::Request.field(fields, "bridge")
          create_bridge = fields.empty? || Remote::Installer::Request.flag(fields, "create_bridge")
          public_mode = Remote.public?
          use_tailscale = fields.empty? ? !public_mode : Remote::Installer::Request.wants_tailscale?(fields)
          auto_harden = Hotdish::HostHardening::Policy.auto?
          harden_summary = Hotdish::HostHardening::Policy.panel_choices.summary
          join_agent = install_panel_url(env)
          join_web = Remote::Join.web_base(env.request.headers["Host"]?, Web.https?(env), public_mode)
          render "src/views/hosts/new.ecr", "src/views/layout.ecr"
        end

        def self.move_page(env : HTTP::Server::Context, error : String? = nil, address : String = "", url : String? = nil, outcomes : Array(Remote::Move::Outcome)? = nil) : String
          title = "Move the panel"
          nav = "hosts"
          current = Remote::Installer.panel_url
          registry = Remote::Controller.registry
          targets = Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE kind = 'remote' ORDER BY name", as: Int64).compact_map { |id| Remote::PanelMove.target(id) }
          online = targets.to_h { |target| {target.id, registry.remote?(target.id).try(&.online?) || false} }
          moving_job = Remote::PanelMove.moving_job
          render "src/views/hosts/move.ecr", "src/views/layout.ecr"
        end

        def self.panel_move_page(env : HTTP::Server::Context, error : String? = nil, address : String? = nil) : String
          id = env.params.url["id"]?.try(&.to_i64?)
          target = id.try { |value| Remote::PanelMove.target(value) }
          return ErrorPages.not_found(env) unless target
          title = "Move the panel to #{target.name}"
          nav = "hosts"
          refusal = Remote::PanelMove.refusal(target.id)
          address ||= Remote::PanelMove.default_address(target)
          local_runs_vms = Remote.panel_role.all?
          render "src/views/hosts/panel_move.ecr", "src/views/layout.ecr"
        end

        def self.start_panel_move(env : HTTP::Server::Context) : String
          id = env.params.url["id"]?.try(&.to_i64?) || return panel_move_page(env)
          address = (env.params.body["address"]? || "").strip
          job_id = Remote::PanelMove.start(id, address, actor(env))
          env.redirect("/jobs/#{job_id}")
          ""
        rescue error : Remote::Error
          env.response.status_code = 422
          panel_move_page(env, VMPresenter.sentence(error.message), address)
        end

        def self.move(env : HTTP::Server::Context) : String
          address = (env.params.body["address"]? || "").strip
          url, outcomes = Remote::Move.run(address, actor(env))
          move_page(env, nil, address, url, outcomes)
        rescue error : Remote::Error
          env.response.status_code = 422
          move_page(env, VMPresenter.sentence(error.message), address || "")
        end

        def self.install_panel_url(env : HTTP::Server::Context) : String?
          header = env.request.headers["Host"]? || ""
          host = Remote.url_host(header)
          fallback = nil
          unless host.empty? || host.in?("localhost", "127.0.0.1", "[::1]") || host.matches?(/\A(?:127|10)\.|\A192\.168\./)
            _, port = Remote.split_address(Remote.listen_address) rescue {"", Remote::DEFAULT_PORT}
            fallback = "https://#{host}:#{port}"
          end
          Remote::Installer.panel_url(fallback)
        end

        def self.make_join(env : HTTP::Server::Context, name : String?, tailscale : Bool, bridge : Bool) : Remote::Join::Created
          agent = install_panel_url(env) || raise Remote::Join::Error.new("the panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults, like 203.0.113.10 or panel.your-tailnet.ts.net")
          web = Remote::Join.web_base(env.request.headers["Host"]?, Web.https?(env), Remote.public?)
          Remote::Join.create(name, tailscale, bridge, agent, web, actor(env))
        end

        def self.join_state(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          env.response.headers["Cache-Control"] = "no-store"
          id = env.params.url["id"]?.try(&.to_i64?)
          Remote::Join.view(id ? Remote::Join.find(id) : nil).to_json
        end

        def self.create_join(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          tailscale = Remote::Installer::Request.wants_tailscale?(fields)
          bridge = Remote::Installer::Request.flag(fields, "create_bridge")
          name = Remote::Installer::Request.field(fields, "name")
          created = make_join(env, name, tailscale, bridge)
          new_server(env, nil, fields, "command", created)
        rescue error : Remote::Join::Error
          env.response.status_code = 422
          new_server(env, VMPresenter.sentence(error.message), fields || Params::Fields.new, "command")
        end

        def self.install_server(env : HTTP::Server::Context) : String?
          fields = Params.from_form(env.params.body)
          begin
            request = Remote::Installer::Request.from_fields(fields)
            if !request.tailscale && !Remote.public?
              raise Remote::Installer::ValidationError.new(Remote::Installer.needs_public_message)
            end
            url = install_panel_url(env) || raise Remote::Installer::ValidationError.new("the panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults, like 203.0.113.10 or panel.your-tailnet.ts.net")
            pending_id = Remote::Installer::Pending.save(request)
            job_id = Remote::Installer.start(request, actor(env), url, pending_id)
            redirect_with(env, "/jobs/#{job_id}", "success", "Installing on #{request.address}. The log is below. If it fails, retry it from the Hosts page.")
          rescue error : Remote::Installer::ValidationError
            env.response.status_code = 422
            fields.delete("password")
            fields.delete("private_key")
            new_server(env, error.message, fields)
          end
        end

        def self.retry_install(env : HTTP::Server::Context) : String?
          id = env.params.url["id"].to_i64?
          pending = id ? Remote::Installer::Pending.find(id) : nil
          return redirect_with(env, "/hosts", "error", "That install is already gone.") unless pending
          return redirect_with(env, "/jobs/#{pending.job_id}", "info", "#{pending.label} is already being installed.") if !pending.failed? && pending.job_id
          request = Remote::Installer::Pending.request_for(pending.id) || return redirect_with(env, "/hosts", "error", "That install is already gone.")
          url = install_panel_url(env) || return redirect_with(env, "/hosts", "error", "The panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults.")
          job_id = Remote::Installer.start(request, actor(env), url, pending.id)
          redirect_with(env, "/jobs/#{job_id}", "success", "Retrying the install on #{pending.label}.")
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

        def self.find_api(env : HTTP::Server::Context) : Row?
          ref = env.params.url["id"]?.try(&.strip) || ""
          id = ref.to_i64?
          id ? rows.find { |row| row.id == id } : rows.find { |row| row.name == ref }
        end

        def self.save_new_vms(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          on = env.params.body["on"]? == "1"
          Hotdish::VMs::Intake.set(row.id, on, actor(env))
          message = on ? "#{row.name} accepts new VMs again." : "#{row.name} won't accept new VMs. The ones already on it keep running."
          redirect_with(env, HostPresenter.path(row.id, "settings"), "success", message)
        end

        def self.save_vm_defaults(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          mode = env.params.body["cpu_mode"]?.presence
          memory = env.params.body["return_memory"]? == "true"
          begin
            Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, mode, actor(env)) unless mode == row.cpu_mode
            Hotdish::VMs::HostDefaults.set_return_memory(row.id, memory, actor(env)) unless memory == row.return_memory
          rescue error : Hotdish::VMs::ValidationError
            return redirect_with(env, HostPresenter.path(row.id, "settings"), "error", VMPresenter.sentence(error.message))
          end
          redirect_with(env, HostPresenter.path(row.id, "settings"), "success", "Saved. New VMs on #{row.name} get these, and VMs already on it keep what they have.")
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
            return redirect_with(env, back_path(env, row), "success", "#{row.name} uses the panel's S3 key again.")
          end
          access = (env.params.body["s3_access_key"]? || "").strip
          secret = (env.params.body["s3_secret_key"]? || "").strip
          prefix = (env.params.body["s3_prefix"]? || "").strip.strip('/')
          if access.empty? && secret.empty? && row.s3_custom
            Hotdish.db.writer.exec("UPDATE hosts SET s3_prefix = ? WHERE id = ?", prefix.empty? ? nil : prefix, row.id)
            Hotdish::Audit.record("host.s3_set", actor(env), target: "host:#{row.name}")
            Remote::Controller.push_config(row.id)
            return redirect_with(env, back_path(env, row), "success", "Saved the S3 prefix for #{row.name} and sent it to the host.")
          end
          if access.empty? || secret.empty?
            return redirect_with(env, back_path(env, row), "error", "Enter both the access key and the secret key.")
          end
          Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix.empty? ? nil : prefix, row.id)
          Hotdish::Audit.record("host.s3_set", actor(env), target: "host:#{row.name}")
          Remote::Controller.push_config(row.id)
          redirect_with(env, back_path(env, row), "success", "Saved the S3 key for #{row.name} and sent it to the host.")
        end

        def self.delete_host(id : Int64) : Nil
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

        def self.harden(env : HTTP::Server::Context, undo : Bool) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          path = HostPresenter.path(row.id, "security")
          if undo
            typed = (env.params.body["confirm_name"]? || "").strip
            return redirect_with(env, path, "error", "Type #{row.name} to confirm undoing the hardening.") unless typed == row.name
          end
          return redirect_with(env, path, "error", "#{row.name} isn't connected right now.") unless Hotdish::Hosts.get?(row.id)
          if running = Hotdish::HostHardening.running_job(row.id)
            return redirect_with(env, "/jobs/#{running}", "info", "#{row.name} already has a hardening job running. Follow along below.")
          end
          if !undo && (checks = Hotdish::HostHardening.cached(row.id)) && !Hotdish::HostHardening::Checklist.current?(checks)
            return redirect_with(env, path, "error", VMPresenter.sentence(Hotdish::HostHardening.outdated_message(row.name)))
          end
          if !undo && !Hotdish::HostHardening::Policy.effective(row.id).factory? && !Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(env, path, "error", VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = undo ? Hotdish::HostHardening.undo(row.id, row.name, actor(env)) : Hotdish::HostHardening.harden(row.id, row.name, actor(env))
          redirect_with(env, "/jobs/#{job_id}", "success", undo ? "Undoing the hardening on #{row.name}." : "Hardening #{row.name}. Follow along below.")
        end

        def self.choice_overrides(body : HTTP::Params) : Hash(String, String)
          policy = Hotdish::HostHardening::Policy
          overrides = {} of String => String
          Hotdish::HostHardening::Policy::SETTINGS.each_key do |key|
            next if key.in?("ssh_allow", "firewall_allow")
            value = (body[key]? || "default").strip
            next if value.empty? || value == "default"
            overrides[key] = policy.normalize(key, value)
          end
          if overrides["ssh_listen"]? == "allowlist"
            overrides["ssh_allow"] = policy.normalize("ssh_allow", body["ssh_allow"]? || "")
          end
          if overrides["firewall"]? == "extra"
            overrides["firewall_allow"] = policy.normalize("firewall_allow", body["firewall_allow"]? || "")
          end
          overrides
        end

        def self.save_choices(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          path = HostPresenter.path(row.id, "security")
          policy = Hotdish::HostHardening::Policy
          begin
            overrides = choice_overrides(env.params.body)
            choices = policy.resolve(policy.defaults, overrides, row.tailscale, row.local? ? policy.agent_port_for_local : 0)
            choices.validate!(row.tailscale)
          rescue error : Hotdish::HostHardening::ChoiceError
            return redirect_with(env, path, "error", VMPresenter.sentence(error.message || "Those choices conflict with each other."))
          end
          unless choices.factory? || Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(env, path, "error", VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = Hotdish::HostHardening.save_choices(row.id, row.name, overrides, actor(env))
          if job_id
            redirect_with(env, "/jobs/#{job_id}", "success", "Saved. Applying the new choices to #{row.name}. If the panel can't reach the host afterwards, the change rolls back on its own.")
          else
            redirect_with(env, path, "success", Hotdish::HostHardening.hardened?(row.id) ? "Saved. Press Apply to push the new choices to #{row.name}." : "Saved. Harden will use these choices on #{row.name}.")
          end
        end

        def self.tailscale_ssh(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          path = HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(env, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = env.params.body["on"]? == "1"
          state = live.set_tailscale_ssh(turn_on)
          Hotdish::HostCache.store_tailscale_ssh(row.id, state)
          Hotdish::Audit.record("host.tailscale_ssh", actor(env), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "Tailscale SSH is on for #{row.name}. From your tailnet: ssh root@#{row.connected_from || row.name}" : "Tailscale SSH is off for #{row.name}."
          redirect_with(env, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(env, row ? HostPresenter.path(row.id, "security") : "/hosts", "error", VMPresenter.sentence(error.message || "couldn't change Tailscale SSH"))
        end

        def self.vm_firewalls(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          path = HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(env, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = env.params.body["on"]? == "1"
          state = live.set_vm_firewalls(turn_on)
          Hotdish::Audit.record("host.vm_firewalls", actor(env), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "VM firewalls are on for #{row.name}. Every VM's traffic on #{row.name} now goes through its firewall. Watch your VMs for a few minutes, and turn this off if any of them stop answering." : "VM firewalls are off for #{row.name}. VM traffic no longer goes through its firewall."
          redirect_with(env, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(env, row ? HostPresenter.path(row.id, "security") : "/hosts", "error", VMPresenter.sentence(error.message || "couldn't change VM firewalls"))
        end

        def self.upgrade(env : HTTP::Server::Context) : String?
          row = find(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(env, "/hosts", "error", "The local host runs the panel's own binary, so it upgrades when the panel does.") if row.local?
          job_id = Remote::Controller.upgrade_agent(row.id, actor(env))
          redirect_with(env, "/jobs/#{job_id}", "success", "Updating the agent on #{row.name}. Follow along below.")
        rescue error : Host::Error | Remote::Error
          redirect_with(env, "/hosts", "error", error.message || "Couldn't start the agent upgrade.")
        end
      end
    end
  end
end
