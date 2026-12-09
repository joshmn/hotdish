require "kemal"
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
    module Routes
      module Firewalls
        extend Helpers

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

        def self.draw : Nil
          get PATH do |env|
            index(env)
          end

          get "#{PATH}/new" do |env|
            edit_page(env, nil, "", [BLANK_ROW])
          end

          post PATH do |env|
            create(env)
          end

          get "#{PATH}/:id" do |env|
            show(env)
          end

          post "#{PATH}/:id" do |env|
            update(env)
          end

          post "#{PATH}/:id/delete" do |env|
            delete(env)
          end

          get "/api/v1/firewalls" do |env|
            Api.call(env) { {firewalls: listings.map { |listing| listing_json(listing) }}.to_json }
          end

          post "/api/v1/firewalls" do |env|
            Api.call(env) do
              firewall = Hotdish::Firewalls::Service.create(json_name(env), json_rules(env), actor(env))
              env.response.status_code = 201
              {firewall: listing_json(listing_for(firewall))}.to_json
            end
          end

          get "/api/v1/firewalls/:id" do |env|
            Api.call(env) { {firewall: listing_json(listing_for(find!(env)))}.to_json }
          end

          post "/api/v1/firewalls/:id" do |env|
            Api.call(env) do
              existing = find!(env)
              name = env.params.json.has_key?("name") ? json_name(env) : existing.name
              inputs = env.params.json.has_key?("rules") ? json_rules(env) : Hotdish::Firewalls::Repo.rules(existing.id).map { |rule| RuleRow.from(rule).input }
              firewall, job_ids = Hotdish::Firewalls::Service.update(existing.id, name, inputs, actor(env))
              {firewall: listing_json(listing_for(firewall)), job_ids: job_ids}.to_json
            end
          end

          post "/api/v1/firewalls/:id/delete" do |env|
            Api.call(env) do
              firewall = find!(env)
              Hotdish::Firewalls::Service.delete(firewall.id, actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.sentence(message : String?) : String
          text = (message || "that failed").strip
          return text if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.find(env : HTTP::Server::Context) : Hotdish::Firewalls::Firewall?
          env.params.url["id"]?.try(&.to_i64?).try { |id| Hotdish::Firewalls::Repo.find?(id) }
        end

        def self.find!(env : HTTP::Server::Context) : Hotdish::Firewalls::Firewall
          find(env) || raise Hotdish::Firewalls::NotFoundError.new("no firewall with that ID")
        end

        def self.listing_for(firewall : Hotdish::Firewalls::Firewall) : Listing
          Listing.new(firewall, Hotdish::Firewalls::Repo.rules(firewall.id), Hotdish::Firewalls::Repo.vms(firewall.id))
        end

        def self.listings : Array(Listing)
          Hotdish::Firewalls::Repo.all.map { |firewall| listing_for(firewall) }
        end

        def self.listing_json(listing : Listing) : NamedTuple
          {
            id:         listing.firewall.id,
            name:       listing.firewall.name,
            created_at: listing.firewall.created_at,
            updated_at: listing.firewall.updated_at,
            rules:      listing.rules.map { |rule| {protocol: rule.protocol, ports: rule.ports_text.presence, source: rule.source, note: rule.note} },
            vms:        listing.vms.map(&.name),
          }
        end

        def self.json_name(env : HTTP::Server::Context) : String
          value = env.params.json["name"]?
          value.is_a?(String) ? value : ""
        end

        def self.json_rules(env : HTTP::Server::Context) : Array(Hotdish::Firewalls::RuleInput)
          raw = env.params.json["rules"]?
          return [] of Hotdish::Firewalls::RuleInput if raw.nil?
          list = raw.as?(Array(JSON::Any)) || raise Hotdish::Firewalls::ValidationError.new("rules has to be a list")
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

        private def self.json_text(entry : Hash(String, JSON::Any), key : String) : String?
          value = entry[key]?
          return unless value
          value.as_s? || value.as_i64?.try(&.to_s)
        end

        def self.form_rows(env : HTTP::Server::Context) : Array(RuleRow)
          body = env.params.body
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

        def self.not_found(env : HTTP::Server::Context) : String
          Pages.not_found(env, "firewalls", "Firewall not found", "There's no firewall with that ID.", PATH, "Back to firewalls")
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "Firewalls"
          nav = "firewalls"
          rows = listings
          render "src/views/firewalls/index.ecr", "src/views/layout.ecr"
        end

        def self.show(env : HTTP::Server::Context) : String
          firewall = find(env)
          return not_found(env) unless firewall
          edit_page(env, firewall, firewall.name, Hotdish::Firewalls::Repo.rules(firewall.id).map { |rule| RuleRow.from(rule) })
        end

        def self.edit_page(env : HTTP::Server::Context, firewall : Hotdish::Firewalls::Firewall?, name : String, rule_rows : Array(RuleRow), error : String? = nil) : String
          title = firewall ? firewall.name : "New firewall"
          nav = "firewalls"
          users = firewall ? Hotdish::Firewalls::Repo.vms(firewall.id) : [] of Hotdish::VMs::VM
          recent_jobs = firewall ? Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::FIREWALL, firewall.id, 20) : [] of Hotdish::Jobs::Job
          subject_paths = JobSubjects.paths_for(recent_jobs)
          recent_places = Hotdish::Jobs::Slots.places(recent_jobs.select(&.waiting?).map(&.id))
          action = firewall ? "#{PATH}/#{firewall.id}" : PATH
          env.set "scripts", "js/firewalls.js"
          render "src/views/firewalls/edit.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          name = env.params.body["name"]?.try(&.strip) || ""
          rows = form_rows(env)
          begin
            firewall = Hotdish::Firewalls::Service.create(name, rows.map(&.input), actor(env))
            redirect_with(env, PATH, "success", "Created #{firewall.name}. It does nothing until you pick it on a VM's Network tab.")
          rescue error : Hotdish::VMs::Error
            Log.info { "couldn't create a firewall: #{error.message}" }
            env.response.status_code = 422
            edit_page(env, nil, name, rows, sentence(error.message))
          end
        end

        def self.update(env : HTTP::Server::Context) : String
          firewall = find(env)
          return not_found(env) unless firewall
          name = env.params.body["name"]?.try(&.strip) || ""
          rows = form_rows(env)
          begin
            updated, job_ids = Hotdish::Firewalls::Service.update(firewall.id, name, rows.map(&.input), actor(env))
            message = job_ids.empty? ? "Saved #{updated.name}." : "Saved #{updated.name}. Pushing the rules to #{job_ids.size == 1 ? "its VMs" : "its VMs on #{job_ids.size} hosts"} now."
            redirect_with(env, "#{PATH}/#{updated.id}", "success", message)
          rescue error : Hotdish::VMs::Error
            Log.info { "couldn't save firewall #{firewall.id}: #{error.message}" }
            env.response.status_code = 422
            edit_page(env, firewall, name, rows, sentence(error.message))
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          firewall = find(env)
          return not_found(env) unless firewall
          unless env.params.body["confirm_name"]? == firewall.name
            return redirect_with(env, "#{PATH}/#{firewall.id}", "error", "That name didn't match, so #{firewall.name} wasn't deleted.")
          end
          begin
            Hotdish::Firewalls::Service.delete(firewall.id, actor(env))
            redirect_with(env, PATH, "success", "Deleted #{firewall.name}.")
          rescue error : Hotdish::VMs::Error
            redirect_with(env, "#{PATH}/#{firewall.id}", "error", sentence(error.message))
          end
        end
      end
    end
  end
end
