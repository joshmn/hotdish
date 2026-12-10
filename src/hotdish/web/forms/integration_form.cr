require "../forms/settings_form"
require "uri"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../s3/providers"
require "../../guest_integrations"

module Hotdish
  module Web
    module Forms
      module IntegrationForm
        extend self

        Log = ::Log.for("integrations")

        class_property s3_test : Proc(String) = -> { Hotdish::S3.test }
        class_property smtp_test : Proc(String) = -> { Hotdish::Mailer.deliver("Hot Dish test email", "This is a test email from Hot Dish. If you can read it, alert email works.") }

        CARDS = [
          Forms::SettingsForm::Card.new("s3", "S3 backups", "Where backups and the nightly database copy go. Any S3-compatible store works.", [
            Forms::SettingsForm::Field.new("s3.provider", "Provider", "select", options: Hotdish::S3::Providers.options.map { |(value, label)| Forms::SettingsForm::Option.new(value, label) }, rule: "optional"),
            Forms::SettingsForm::Field.new("s3.endpoint", "Endpoint", "text", help: "Empty means AWS. Anywhere else, the full URL, like https://s3.example.com.", rule: "url"),
            Forms::SettingsForm::Field.new("s3.region", "Region", "text", rule: "required"),
            Forms::SettingsForm::Field.new("s3.bucket", "Bucket", "text", rule: "required"),
            Forms::SettingsForm::Field.new("s3.prefix", "Prefix", "text", help: "Everything Hot Dish uploads goes under this path in the bucket."),
            Forms::SettingsForm::Field.new("s3.access_key", "Access key", "secret"),
            Forms::SettingsForm::Field.new("s3.secret_key", "Secret key", "secret"),
            Forms::SettingsForm::Field.new("s3.path_style", "Use path-style URLs", "bool", help: "On for MinIO and most self-hosted stores."),
          ], "Test S3"),
          Forms::SettingsForm::Card.new("smtp", "Email", "Alert emails are sent through this SMTP server.", [
            Forms::SettingsForm::Field.new("smtp.host", "Host", "text", rule: "host"),
            Forms::SettingsForm::Field.new("smtp.port", "Port", "int", min: 1, max: 65535),
            Forms::SettingsForm::Field.new("smtp.tls", "Encryption", "select", options: Forms::SettingsForm::TLS_MODES),
            Forms::SettingsForm::Field.new("smtp.username", "Username", "text"),
            Forms::SettingsForm::Field.new("smtp.password", "Password", "secret"),
            Forms::SettingsForm::Field.new("smtp.from", "From address", "text", rule: "email"),
            Forms::SettingsForm::Field.new("smtp.recipients", "Recipients", "text", help: "Separate addresses with commas.", rule: "email_list"),
          ], "Send test email"),
          Forms::SettingsForm::Card.new("tailscale", "Tailscale", "New VMs join your tailnet. With an OAuth client, Hot Dish makes a single-use key for each VM and removes the device when you delete the VM. Without one, every VM uses the static auth key.", [
            Forms::SettingsForm::Field.new("tailscale.oauth_client_id", "OAuth client ID", "text"),
            Forms::SettingsForm::Field.new("tailscale.oauth_client_secret", "OAuth client secret", "secret", help: "Needs the auth keys and devices scopes."),
            Forms::SettingsForm::Field.new("tailscale.tailnet", "Tailnet", "text", help: "A - means your default tailnet.", rule: "tailnet"),
            Forms::SettingsForm::Field.new("tailscale.tags", "Tags", "text", help: "Put on the keys Hot Dish makes. Separate them with commas.", rule: "tags"),
            Forms::SettingsForm::Field.new("tailscale.auth_key", "Static auth key", "secret", help: "Only used when there's no OAuth client."),
          ], "Test Tailscale"),
          Forms::SettingsForm::Card.new("deadman", "Dead man's switch", "The panel pings this URL every interval, as long as it's running and every host is checking in. If the panel goes down or a host goes quiet, the pings stop, and the service watching this URL can tell you.", [
            Forms::SettingsForm::Field.new("deadman.url", "Ping URL", "text", help: "Only the panel sends these pings. A host you turned off on purpose stops them too, until you remove it from Hosts or it comes back.", rule: "url"),
            Forms::SettingsForm::Field.new("deadman.interval_seconds", "Interval (seconds)", "int", min: 10, max: 86400),
          ]),
          Forms::SettingsForm::Card.new("signoz", "SigNoz", "Where VMs send their metrics and logs once you install SigNoz on them. You install it from each VM's Settings tab, under VM setup.", [
            Forms::SettingsForm::Field.new("signoz.endpoint", "Endpoint", "text", help: "SigNoz Cloud: https://ingest.<region>.signoz.cloud:443, with your region (us, eu or in). Your own SigNoz: its OTLP HTTP address, like http://signoz.example.com:4318.", rule: "url", placeholder: "https://ingest.us.signoz.cloud:443"),
            Forms::SettingsForm::Field.new("signoz.ingestion_key", "Ingestion key", "secret", help: "Get it from SigNoz Cloud under Settings, Ingestion. For your own SigNoz, leave it empty unless something in front of it asks for one."),
          ], "Test SigNoz", notes: ["VMs that already have SigNoz installed keep the old endpoint and key until you press Update on each one."]),
        ]

        def find_card(id : String?) : Forms::SettingsForm::Card?
          CARDS.find { |card| card.id == id }
        end

        def path(card : Forms::SettingsForm::Card) : String
          "/system/integrations/#{card.id}"
        end

        def set_up?(card : Forms::SettingsForm::Card) : Bool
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

        def test_values(card : Forms::SettingsForm::Card, params : Hash(String, String)) : {Hash(String, String), Array(String), Array(String)}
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
            raw = field.kind == "bool" ? (Forms::SettingsForm.truthy?(params[field.key]?) ? "true" : "false") : (params[field.key]? || "").strip
            normalized, problem = Forms::SettingsForm.normalize(field, raw)
            if problem
              problems << "#{field.label}: #{problem}"
            else
              overrides[field.key] = normalized
            end
          end
          {overrides, typed_secrets, problems}
        end

        def perform_test(card_id : String) : {Bool, String}
          case card_id
          when "s3"
            {true, IntegrationForm.s3_test.call}
          when "smtp"
            {true, IntegrationForm.smtp_test.call}
          when "tailscale"
            Hotdish::Tailscale.check
          when "signoz"
            Hotdish::GuestIntegrations::Signoz.test
          else
            {false, "there's no test for this card"}
          end
        rescue error : Hotdish::Mailer::Error
          Log.error { "test email failed: #{Forms::SettingsForm.redact(error.message || "no details")}" }
          {false, error.message || "the mail server turned the message down"}
        rescue error
          Log.error { "#{card_id} test failed: #{Forms::SettingsForm.redact(error.message || "no details")}" }
          {false, error.message || "the test failed with no details"}
        end
      end
    end
  end
end
