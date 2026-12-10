require "../controller"
require "json"
require "uri"
require "../helpers"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/job_text"
require "../presenters/job_subjects"
require "../../firewalls"

module Hotdish
  module Web
    module Controllers
      class FirewallsController < Controller
        Log = ::Log.for("web.firewalls")

        PATH          = "/network/firewalls"
        ROW_KEY       = /\Arule_protocol_(\d+)\z/
        SOURCE_KINDS  = {"any", "tailnet", "custom"}
        BLANK_ROW     = RuleRow.new("tcp", "", "any", "", "")
        PROTOCOL_LIST = [{"tcp", "TCP"}, {"udp", "UDP"}, {"icmp", "ICMP (ping)"}, {"any", "Any"}]
        SOURCE_LIST   = [{"any", "Anywhere"}, {"tailnet", "My tailnet"}, {"custom", "These addresses"}]

        record RuleRow, protocol : String, ports : String, source_kind : String, cidr : String, note : String do
          def self.from(rule : Hotdish::Firewalls::Rule) : RuleRow
            new(rule.protocol, rule.ports_text, rule.source_kind, rule.cidr, rule.note)
          end

          def input : Hotdish::Firewalls::RuleInput
            Hotdish::Firewalls::RuleInput.new(protocol, ports, source_kind == "custom" ? (cidr.presence || "custom") : source_kind, note)
          end
        end

        record Listing, firewall : Hotdish::Firewalls::Firewall, rules : Array(Hotdish::Firewalls::Rule), vms : Array(Hotdish::VMs::VM)

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/network/firewalls", Hotdish::Web::Controllers::FirewallsController, :index
            route :head, "/network/firewalls", Hotdish::Web::Controllers::FirewallsController, :index
            route :get, "/network/firewalls/new", Hotdish::Web::Controllers::FirewallsController, :new_firewall
            route :head, "/network/firewalls/new", Hotdish::Web::Controllers::FirewallsController, :new_firewall
            route :post, "/network/firewalls", Hotdish::Web::Controllers::FirewallsController, :create
            route :get, "/network/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :show
            route :head, "/network/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :show
            route :post, "/network/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :update
            route :post, "/network/firewalls/:id/delete", Hotdish::Web::Controllers::FirewallsController, :delete
            route :get, "/api/v1/firewalls", Hotdish::Web::Controllers::FirewallsController, :api_index
            route :head, "/api/v1/firewalls", Hotdish::Web::Controllers::FirewallsController, :api_index
            route :post, "/api/v1/firewalls", Hotdish::Web::Controllers::FirewallsController, :api_create
            route :get, "/api/v1/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :api_show
            route :head, "/api/v1/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :api_show
            route :post, "/api/v1/firewalls/:id", Hotdish::Web::Controllers::FirewallsController, :api_update
            route :post, "/api/v1/firewalls/:id/delete", Hotdish::Web::Controllers::FirewallsController, :api_delete
          end
        end

        def new_firewall : String
          edit_page(nil, "", [BLANK_ROW])
        end

        def api_index : String
          Api.call(context) { {firewalls: listings.map { |listing| listing_json(listing) }}.to_json }
        end

        def api_create : String
          Api.call(context) do
            firewall = Hotdish::Firewalls::Service.create(json_name(), json_rules(), actor(context))
            response.status_code = 201
            {firewall: listing_json(listing_for(firewall))}.to_json
          end
        end

        def api_show : String
          Api.call(context) { {firewall: listing_json(listing_for(find!()))}.to_json }
        end

        def api_update : String
          Api.call(context) do
            existing = find!()
            name = RequestData.json(context).has_key?("name") ? json_name() : existing.name
            inputs = RequestData.json(context).has_key?("rules") ? json_rules() : Hotdish::Firewalls::Repo.rules(existing.id).map { |rule| RuleRow.from(rule).input }
            firewall, job_ids = Hotdish::Firewalls::Service.update(existing.id, name, inputs, actor(context))
            {firewall: listing_json(listing_for(firewall)), job_ids: job_ids}.to_json
          end
        end

        def api_delete : String
          Api.call(context) do
            firewall = find!()
            Hotdish::Firewalls::Service.delete(firewall.id, actor(context))
            {ok: true}.to_json
          end
        end

        def sentence(message : String?) : String
          text = (message || "that failed").strip
          return text if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def find : Hotdish::Firewalls::Firewall?
          request.matched_route.params["id"]?.try(&.to_i64?).try { |id| Hotdish::Firewalls::Repo.find?(id) }
        end

        def find! : Hotdish::Firewalls::Firewall
          find() || raise Hotdish::Firewalls::NotFoundError.new("no firewall with that ID")
        end

        def listing_for(firewall : Hotdish::Firewalls::Firewall) : Listing
          Listing.new(firewall, Hotdish::Firewalls::Repo.rules(firewall.id), Hotdish::Firewalls::Repo.vms(firewall.id))
        end

        def listings : Array(Listing)
          Hotdish::Firewalls::Repo.all.map { |firewall| listing_for(firewall) }
        end

        def listing_json(listing : Listing) : NamedTuple
          {
            id:         listing.firewall.id,
            name:       listing.firewall.name,
            created_at: listing.firewall.created_at,
            updated_at: listing.firewall.updated_at,
            rules:      listing.rules.map { |rule| {protocol: rule.protocol, ports: rule.ports_text.presence, source: rule.source, note: rule.note} },
            vms:        listing.vms.map(&.name),
          }
        end

        def json_name : String
          value = RequestData.json(context)["name"]?
          value.try(&.as_s?) || ""
        end

        def json_rules : Array(Hotdish::Firewalls::RuleInput)
          raw = RequestData.json(context)["rules"]?
          return [] of Hotdish::Firewalls::RuleInput if raw.nil? || raw.raw.nil?
          list = raw.as_a? || raise Hotdish::Firewalls::ValidationError.new("rules has to be a list")
          list.map do |item|
            entry = item.as_h? || raise Hotdish::Firewalls::ValidationError.new("each rule has to be an object")
            Hotdish::Firewalls::RuleInput.new(
              json_text(entry, "protocol") || "",
              json_text(entry, "ports") || json_text(entry, "port") || "",
              json_text(entry, "source") || "any",
              json_text(entry, "note") || ""
            )
          end
        end

        private def json_text(entry : Hash(String, JSON::Any), key : String) : String?
          value = entry[key]?
          return unless value
          value.as_s? || value.as_i64?.try(&.to_s)
        end

        def form_rows : Array(RuleRow)
          body = RequestData.form(context)
          indexes = [] of Int32
          body.each { |key, _| ROW_KEY.match(key).try { |match| indexes << match[1].to_i } }
          indexes = indexes.uniq.sort!
          indexes.map do |index|
            kind = body["rule_source_#{index}"]?.try(&.strip) || "any"
            RuleRow.new(
              body["rule_protocol_#{index}"]?.try(&.strip) || "",
              body["rule_ports_#{index}"]?.try(&.strip) || "",
              SOURCE_KINDS.includes?(kind) ? kind : "any",
              body["rule_cidr_#{index}"]?.try(&.strip) || "",
              body["rule_note_#{index}"]?.try(&.strip) || ""
            )
          end
        end

        def not_found : String
          Pages.not_found(context, "firewalls", "Firewall not found", "There's no firewall with that ID.", PATH, "Back to firewalls")
        end

        def index : String
          title = "Firewalls"
          nav = "firewalls"
          rows = listings
          render "firewalls/index.ecr"
        end

        def show : String
          firewall = find()
          return not_found() unless firewall
          edit_page(firewall, firewall.name, Hotdish::Firewalls::Repo.rules(firewall.id).map { |rule| RuleRow.from(rule) })
        end

        def edit_page(firewall : Hotdish::Firewalls::Firewall?, name : String, rule_rows : Array(RuleRow), error : String? = nil) : String
          title = firewall ? firewall.name : "New firewall"
          nav = "firewalls"
          users = firewall ? Hotdish::Firewalls::Repo.vms(firewall.id) : [] of Hotdish::VMs::VM
          recent_jobs = firewall ? Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::FIREWALL, firewall.id, 20) : [] of Hotdish::Jobs::Job
          subject_paths = JobSubjects.paths_for(recent_jobs)
          recent_places = Hotdish::Jobs::Slots.places(recent_jobs.select(&.waiting?).map(&.id))
          action = firewall ? "#{PATH}/#{firewall.id}" : PATH
          context.page.scripts = "js/firewalls.js"
          render "firewalls/edit.ecr"
        end

        def create : String
          name = RequestData.form(context)["name"]?.try(&.strip) || ""
          rows = form_rows()
          begin
            firewall = Hotdish::Firewalls::Service.create(name, rows.map(&.input), actor(context))
            redirect_with(context, PATH, "success", "Created #{firewall.name}. It does nothing until you pick it on a VM's Network tab.")
          rescue error : Hotdish::VMs::Error
            Log.info { "couldn't create a firewall: #{error.message}" }
            response.status_code = 422
            edit_page(nil, name, rows, sentence(error.message))
          end
        end

        def update : String
          firewall = find()
          return not_found() unless firewall
          name = RequestData.form(context)["name"]?.try(&.strip) || ""
          rows = form_rows()
          begin
            updated, job_ids = Hotdish::Firewalls::Service.update(firewall.id, name, rows.map(&.input), actor(context))
            message = job_ids.empty? ? "Saved #{updated.name}." : "Saved #{updated.name}. Pushing the rules to #{job_ids.size == 1 ? "its VMs" : "its VMs on #{job_ids.size} hosts"} now."
            redirect_with(context, "#{PATH}/#{updated.id}", "success", message)
          rescue error : Hotdish::VMs::Error
            Log.info { "couldn't save firewall #{firewall.id}: #{error.message}" }
            response.status_code = 422
            edit_page(firewall, name, rows, sentence(error.message))
          end
        end

        def delete : String
          firewall = find()
          return not_found() unless firewall
          unless RequestData.form(context)["confirm_name"]? == firewall.name
            return redirect_with(context, "#{PATH}/#{firewall.id}", "error", "That name didn't match, so #{firewall.name} wasn't deleted.")
          end
          begin
            Hotdish::Firewalls::Service.delete(firewall.id, actor(context))
            redirect_with(context, PATH, "success", "Deleted #{firewall.name}.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, "#{PATH}/#{firewall.id}", "error", sentence(error.message))
          end
        end
      end
    end
  end
end
