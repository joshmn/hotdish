require "kemal"
require "uri"
require "../helpers"
require "../auth_handler"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../s3/providers"
require "../../guest_integrations"

module Hotdish
  module Web
    module SettingsForm
      record Option, value : String, label : String

      record Field,
        key : String,
        label : String,
        kind : String,
        help : String? = nil,
        options : Array(Option) = [] of Option,
        min : Float64? = nil,
        max : Float64? = nil,
        step : String? = nil,
        rule : String? = nil,
        placeholder : String? = nil do
        def secret? : Bool
          kind == "secret"
        end

        def input_id : String
          "field_" + key.gsub(/[^a-z0-9]/, "_")
        end
      end

      record Card, id : String, title : String, intro : String, fields : Array(Field), test_label : String? = nil, notes : Array(String) = [] of String, warning : String? = nil

      record Result, changes : Hash(String, {String, String}), errors : Array(String) do
        def ok? : Bool
          errors.empty?
        end

        def changed : Array(String)
          changes.keys
        end
      end

      TLS_MODES = [Option.new("starttls", "STARTTLS"), Option.new("implicit", "Implicit TLS"), Option.new("none", "None")]

      def self.effective(key : String) : String
        return Hotdish::S3::Providers.infer(Settings.string("s3.endpoint")) if key == "s3.provider" && Settings.string(key).empty?
        if key == "vm.username" && !Settings.stored?(key)
          image = Hotdish.db.reader.query_one?("SELECT default_username FROM images WHERE name = ?", Settings.string("vm.image"), as: String)
          return image if image
        end
        Settings.string(key)
      end

      def self.current_values(fields : Array(Field)) : Hash(String, String)
        values = {} of String => String
        fields.each { |field| values[field.key] = effective(field.key) unless field.secret? }
        values
      end

      def self.redact(text : String) : String
        secrets = Settings::SECRETS.compact_map { |key| Settings.secret(key) }.reject(&.empty?)
        Shell.redact(text, secrets)
      end

      def self.submitted_values(fields : Array(Field), params : Hash(String, String)) : Hash(String, String)
        values = {} of String => String
        fields.each do |field|
          next if field.secret?
          values[field.key] = field.kind == "bool" ? (truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
        end
        values
      end

      def self.truthy?(value : String?) : Bool
        !value.nil? && value.in?("true", "on", "1")
      end

      def self.apply(fields : Array(Field), params : Hash(String, String), actor : Hotdish::Audit::Actor, target : String, record_values : Bool = false, clear : Array(String) = [] of String) : Result
        changes = {} of String => {String, String}
        errors = [] of String
        writes = [] of {Field, String}
        cleared = [] of String
        clear.uniq.each do |key|
          field = fields.find { |candidate| candidate.key == key && candidate.secret? }
          if field
            cleared << key if Settings.secret_set?(key)
          else
            errors << "#{key} can't be cleared."
          end
        end
        fields.each do |field|
          if field.secret?
            next if cleared.includes?(field.key)
            replacement = params[field.key]?
            next if replacement.nil? || replacement.empty?
            writes << {field, replacement}
            changes[field.key] = {"", ""}
            next
          end
          raw = field.kind == "bool" ? (truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
          normalized, problem = normalize(field, raw)
          if problem
            errors << "#{field.label}: #{problem}"
            next
          end
          previous = effective(field.key)
          next if previous == normalized
          writes << {field, normalized}
          changes[field.key] = {previous, normalized}
        end
        return Result.new({} of String => {String, String}, errors) unless errors.empty?
        writes.each do |(field, value)|
          field.secret? ? Settings.set_secret(field.key, value) : Settings.set(field.key, value)
        end
        cleared.each do |key|
          Settings.delete(key)
          changes[key] = {"", ""}
        end
        unless changes.empty?
          names = changes.keys - cleared
          details = if record_values
                      {fields: names, changes: changes.reject { |key, _| fields.find { |field| field.key == key }.try(&.secret?) }.transform_values { |pair| {from: pair[0], to: pair[1]} }}
                    elsif cleared.empty?
                      {fields: names}
                    else
                      {fields: names, cleared: cleared}
                    end
          Hotdish::Audit.record("settings.update", actor, target: target, details: details)
        end
        Result.new(changes, errors)
      end

      def self.normalize(field : Field, raw : String) : {String, String?}
        case field.kind
        when "bool"
          {raw, nil}
        when "int"
          return {"", nil} if raw.empty? && field.rule == "blank"
          number = raw.to_i64?
          return {raw, "enter a whole number"} unless number
          return {raw, "must be at least #{field.min.try(&.to_i64)}"} if field.min && number < field.min.as(Float64)
          return {raw, "must be at most #{field.max.try(&.to_i64)}"} if field.max && number > field.max.as(Float64)
          {number.to_s, nil}
        when "float"
          number = raw.to_f?
          return {raw, "enter a number"} unless number && number.finite?
          return {raw, "must be at least #{field.min}"} if field.min && number < field.min.as(Float64)
          return {raw, "must be at most #{field.max}"} if field.max && number > field.max.as(Float64)
          {number.to_s, nil}
        when "select"
          return {effective(field.key), nil} if raw.empty? && field.rule == "optional"
          field.options.any? { |option| option.value == raw } ? {raw, nil} : {raw, "pick one of the options"}
        else
          rule_check(field, raw)
        end
      end

      def self.rule_check(field : Field, raw : String) : {String, String?}
        case field.rule
        when "url"
          return {raw, nil} if raw.empty?
          valid_http_url?(raw) ? {raw, nil} : {raw, "enter a full URL starting with http:// or https://"}
        when "required"
          raw.empty? ? {raw, "is required"} : {raw, nil}
        when "email"
          raw.empty? || valid_email?(raw) ? {raw, nil} : {raw, "enter a valid email address"}
        when "email_list"
          list = raw.split(/[\s,]+/).reject(&.empty?)
          list.all? { |entry| valid_email?(entry) } ? {list.join(", "), nil} : {raw, "enter email addresses, separated by commas"}
        when "tags"
          list = raw.split(/[\s,]+/).reject(&.empty?)
          return {raw, "enter at least one tag"} if list.empty?
          list.all?(&.matches?(/\Atag:[a-zA-Z][a-zA-Z0-9-]*\z/)) ? {list.join(", "), nil} : {raw, "tags look like tag:hotdish"}
        when "dns"
          list = raw.split(/[\s,]+/).reject(&.empty?)
          return {raw, "enter at least one IP address"} if list.empty?
          list.all? { |entry| valid_ip?(entry) } ? {list.join(","), nil} : {raw, "enter IP addresses, separated by commas"}
        when "iso_folder"
          return {raw, nil} if raw.empty?
          begin
            {IsoRules.check_folder!(raw), nil}
          rescue error : IsoRules::Refused
            {raw, error.message.to_s}
          end
        when "username"
          raw.empty? || raw.matches?(/\A[a-z_][a-z0-9_-]{0,31}\z/) ? {raw, nil} : {raw, "use lowercase letters, numbers, dashes and underscores"}
        when "tailnet"
          raw.matches?(/\A[A-Za-z0-9.@_-]+\z/) ? {raw, nil} : {raw, "use a tailnet name, or - for the default"}
        when "host"
          raw.empty? || raw.matches?(/\A[A-Za-z0-9._:\[\]-]+\z/) ? {raw, nil} : {raw, "enter a host name"}
        when "ip_list"
          begin
            {Hotdish::HostHardening::Policy.normalize("ssh_allow", raw), nil}
          rescue error : Hotdish::HostHardening::ChoiceError
            {raw, error.message.to_s}
          end
        when "firewall_list"
          begin
            {Hotdish::HostHardening::Policy.normalize("firewall_allow", raw), nil}
          rescue error : Hotdish::HostHardening::ChoiceError
            {raw, error.message.to_s}
          end
        when "agent_url"
          return {raw, nil} if raw.empty?
          begin
            {Hotdish::Remote.public_url_for(raw), nil}
          rescue error : Hotdish::Remote::Error
            {raw, error.message.to_s}
          end
        else
          raw.size > 500 ? {raw, "is too long (500 characters at most)"} : {raw, nil}
        end
      end

      def self.valid_http_url?(value : String) : Bool
        uri = URI.parse(value)
        scheme = uri.scheme
        !!(scheme && scheme.in?("http", "https") && uri.host && !uri.host.to_s.empty?)
      rescue URI::Error
        false
      end

      def self.valid_email?(value : String) : Bool
        value.matches?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)
      end

      def self.valid_ip?(value : String) : Bool
        ::Socket::IPAddress.new(value, 0)
        true
      rescue ::Socket::Error | ArgumentError
        false
      end

      def self.params_hash(params : HTTP::Params) : Hash(String, String)
        hash = {} of String => String
        params.each { |key, value| hash[key] ||= value }
        hash
      end
    end

    module Routes
      module Integrations
        extend Helpers

        Log = ::Log.for("integrations")

        CARDS = [
          SettingsForm::Card.new("s3", "S3 backups", "Where backups and the nightly database copy go. Any S3-compatible store works.", [
            SettingsForm::Field.new("s3.provider", "Provider", "select", options: Hotdish::S3::Providers.options.map { |(value, label)| SettingsForm::Option.new(value, label) }, rule: "optional"),
            SettingsForm::Field.new("s3.endpoint", "Endpoint", "text", help: "Empty means AWS. Anywhere else, the full URL, like https://s3.example.com.", rule: "url"),
            SettingsForm::Field.new("s3.region", "Region", "text", rule: "required"),
            SettingsForm::Field.new("s3.bucket", "Bucket", "text", rule: "required"),
            SettingsForm::Field.new("s3.prefix", "Prefix", "text", help: "Everything Hot Dish uploads goes under this path in the bucket."),
            SettingsForm::Field.new("s3.access_key", "Access key", "secret"),
            SettingsForm::Field.new("s3.secret_key", "Secret key", "secret"),
            SettingsForm::Field.new("s3.path_style", "Use path-style URLs", "bool", help: "On for MinIO and most self-hosted stores."),
          ], "Test S3"),
          SettingsForm::Card.new("smtp", "Email", "Alert emails are sent through this SMTP server.", [
            SettingsForm::Field.new("smtp.host", "Host", "text", rule: "host"),
            SettingsForm::Field.new("smtp.port", "Port", "int", min: 1, max: 65535),
            SettingsForm::Field.new("smtp.tls", "Encryption", "select", options: SettingsForm::TLS_MODES),
            SettingsForm::Field.new("smtp.username", "Username", "text"),
            SettingsForm::Field.new("smtp.password", "Password", "secret"),
            SettingsForm::Field.new("smtp.from", "From address", "text", rule: "email"),
            SettingsForm::Field.new("smtp.recipients", "Recipients", "text", help: "Separate addresses with commas.", rule: "email_list"),
          ], "Send test email"),
          SettingsForm::Card.new("tailscale", "Tailscale", "New VMs join your tailnet. With an OAuth client, Hot Dish makes a single-use key for each VM and removes the device when you delete the VM. Without one, every VM uses the static auth key.", [
            SettingsForm::Field.new("tailscale.oauth_client_id", "OAuth client ID", "text"),
            SettingsForm::Field.new("tailscale.oauth_client_secret", "OAuth client secret", "secret", help: "Needs the auth keys and devices scopes."),
            SettingsForm::Field.new("tailscale.tailnet", "Tailnet", "text", help: "A - means your default tailnet.", rule: "tailnet"),
            SettingsForm::Field.new("tailscale.tags", "Tags", "text", help: "Put on the keys Hot Dish makes. Separate them with commas.", rule: "tags"),
            SettingsForm::Field.new("tailscale.auth_key", "Static auth key", "secret", help: "Only used when there's no OAuth client."),
          ], "Test Tailscale"),
          SettingsForm::Card.new("github", "Updates", "The panel uses this token to download new Hot Dish versions from GitHub and hands them to your hosts, so the hosts never need a token. A fine-grained token with read access to the repository's contents is enough.", [
            SettingsForm::Field.new("github.token", "GitHub token", "secret"),
          ]),
          SettingsForm::Card.new("deadman", "Dead man's switch", "The panel pings this URL every interval, as long as it's running and every host is checking in. If the panel goes down or a host goes quiet, the pings stop, and the service watching this URL can tell you.", [
            SettingsForm::Field.new("deadman.url", "Ping URL", "text", help: "Only the panel sends these pings. A host you turned off on purpose stops them too, until you remove it from Hosts or it comes back.", rule: "url"),
            SettingsForm::Field.new("deadman.interval_seconds", "Interval (seconds)", "int", min: 10, max: 86400),
          ]),
          SettingsForm::Card.new("signoz", "SigNoz", "Where VMs send their metrics and logs once you install SigNoz on them. You install it from each VM's Settings tab, under VM setup.", [
            SettingsForm::Field.new("signoz.endpoint", "Endpoint", "text", help: "SigNoz Cloud: https://ingest.<region>.signoz.cloud:443, with your region (us, eu or in). Your own SigNoz: its OTLP HTTP address, like http://signoz.example.com:4318.", rule: "url", placeholder: "https://ingest.us.signoz.cloud:443"),
            SettingsForm::Field.new("signoz.ingestion_key", "Ingestion key", "secret", help: "Get it from SigNoz Cloud under Settings, Ingestion. For your own SigNoz, leave it empty unless something in front of it asks for one."),
          ], "Test SigNoz", notes: ["VMs that already have SigNoz installed keep the old endpoint and key until you press Update on each one."]),
        ]

        def self.draw : Nil
          get "/system/integrations" do |env|
            index(env)
          end

          get "/system/integrations/:card" do |env|
            card = find_card(env.params.url["card"]?)
            card ? page(env, card) : not_found(env)
          end

          post "/system/integrations/:card" do |env|
            save(env)
          end

          post "/system/integrations/:card/test" do |env|
            run_test(env)
          end
        end

        def self.find_card(id : String?) : SettingsForm::Card?
          CARDS.find { |card| card.id == id }
        end

        def self.path(card : SettingsForm::Card) : String
          "/system/integrations/#{card.id}"
        end

        def self.set_up?(card : SettingsForm::Card) : Bool
          case card.id
          when "s3"
            !Settings.string("s3.bucket").strip.empty? && Settings.secret_set?("s3.access_key") && Settings.secret_set?("s3.secret_key")
          when "smtp"
            !Settings.string("smtp.host").strip.empty? && !Settings.string("smtp.from").strip.empty?
          when "tailscale"
            (!Settings.string("tailscale.oauth_client_id").empty? && Settings.secret_set?("tailscale.oauth_client_secret")) || Settings.secret_set?("tailscale.auth_key")
          else
            card.fields.any? { |field| field.secret? ? Settings.secret_set?(field.key) : Settings.stored?(field.key) && !Settings.string(field.key).strip.empty? }
          end
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "Integrations"
          nav = "integrations"
          cards = CARDS.map { |card| {card, set_up?(card)} }
          render "src/views/system/integrations.ecr", "src/views/layout.ecr"
        end

        def self.page(env : HTTP::Server::Context, card : SettingsForm::Card, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String, test_result : {Bool, String}? = nil) : String
          title = card.title
          nav = "integrations"
          values = SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          card.fields.each { |field| secret_state[field.key] = Settings.secret_set?(field.key) if field.secret? }
          env.set "scripts", card.id == "s3" ? "js/system.js js/s3.js" : "js/system.js"
          tabs = CARDS.map { |item| {item.title, path(item), item.id == card.id} }
          render "src/views/system/integration.ecr", "src/views/layout.ecr"
        end

        def self.save(env : HTTP::Server::Context) : String?
          card = find_card(env.params.url["card"]?)
          return not_found(env) unless card
          params = SettingsForm.params_hash(env.params.body)
          result = SettingsForm.apply(card.fields, params, actor(env), "integrations.#{card.id}", clear: env.params.body.fetch_all("clear[]"))
          unless result.ok?
            env.response.status_code = 422
            return page(env, card, result.errors, SettingsForm.submitted_values(card.fields, params))
          end
          message = result.changes.empty? ? "No changes to #{card.title}." : "Saved #{card.title}."
          redirect_with(env, path(card), "success", message)
        end

        def self.run_test(env : HTTP::Server::Context) : String?
          card = find_card(env.params.url["card"]?)
          return not_found(env) unless card && card.test_label
          params = SettingsForm.params_hash(env.params.body)
          overrides, typed_secrets, problems = test_values(card, params)
          ok, message = if problems.empty?
                          Settings.with_overrides(overrides) { perform_test(card.id) }
                        else
                          {false, problems.join(", ")}
                        end
          message = Shell.redact(SettingsForm.redact(message), typed_secrets)[0, 600]
          Hotdish::Audit.record("integration.test", actor(env), target: card.id, details: {ok: ok, unsaved: !overrides.empty?}, result: ok ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          if json_request?(env)
            env.response.content_type = "application/json"
            return {ok: ok, message: message}.to_json
          end
          page(env, card, submitted: SettingsForm.submitted_values(card.fields, params), test_result: {ok, message})
        end

        def self.json_request?(env : HTTP::Server::Context) : Bool
          env.request.headers["Accept"]?.try(&.includes?("application/json")) || false
        end

        def self.test_values(card : SettingsForm::Card, params : Hash(String, String)) : {Hash(String, String), Array(String), Array(String)}
          overrides = {} of String => String
          typed_secrets = [] of String
          problems = [] of String
          card.fields.each do |field|
            if field.secret?
              typed = params[field.key]?
              next if typed.nil? || typed.empty?
              overrides[field.key] = typed
              typed_secrets << typed
              next
            end
            next unless field.kind == "bool" || params.has_key?(field.key)
            raw = field.kind == "bool" ? (SettingsForm.truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
            normalized, problem = SettingsForm.normalize(field, raw)
            if problem
              problems << "#{field.label}: #{problem}"
            else
              overrides[field.key] = normalized
            end
          end
          {overrides, typed_secrets, problems}
        end

        def self.perform_test(card_id : String) : {Bool, String}
          case card_id
          when "s3"
            {true, Hotdish::S3.test}
          when "smtp"
            {true, Hotdish::Mailer.deliver("Hot Dish test email", "This is a test email from Hot Dish. If you can read it, alert email works.")}
          when "tailscale"
            Hotdish::Tailscale.check
          when "signoz"
            Hotdish::GuestIntegrations::Signoz.test
          else
            {false, "there's no test for this card"}
          end
        rescue error : Hotdish::Mailer::Error
          Log.error { "test email failed: #{SettingsForm.redact(error.message || "no details")}" }
          {false, error.message || "the mail server turned the message down"}
        rescue error
          Log.error { "#{card_id} test failed: #{SettingsForm.redact(error.message || "no details")}" }
          {false, error.message || "the test failed with no details"}
        end

        def self.not_found(env : HTTP::Server::Context) : String
          env.response.status_code = 404
          env.response.content_type = "text/plain"
          "not found"
        end
      end
    end
  end
end
