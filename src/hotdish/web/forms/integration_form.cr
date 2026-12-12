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

        ACCESS_POLICIES = [Forms::SettingsForm::Option.new("allowlist", "Allow listed users"), Forms::SettingsForm::Option.new("all", "Allow all authenticated users"), Forms::SettingsForm::Option.new("block", "Block all users")]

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
            Forms::SettingsForm::Field.new("tailscale.panel_address", "Give the panel its own address", "bool", help: "Puts the panel on your tailnet over HTTPS, with no port to remember. Needs the OAuth client."),
            Forms::SettingsForm::Field.new("tailscale.panel_name", "Panel name", "text", help: "The first part of the panel's address, like hotdish in hotdish.your-tailnet.ts.net.", rule: "panel_name"),
          ], "Test Tailscale"),
          Forms::SettingsForm::Card.new("tailscale-auth", "Tailscale sign-in", "Sign in through Tailscale Serve using your Tailscale identity. Allowed logins get full access as the Hot Dish account below, without its password or two-factor code.", [
            Forms::SettingsForm::Field.new("auth.tailscale.enabled", "Enable Tailscale sign-in", "bool"),
            Forms::SettingsForm::Field.new("auth.tailscale.username", "Hot Dish username", "text", help: "An existing account. Password sign-in stays available.", rule: "existing_user"),
            Forms::SettingsForm::Field.new("auth.tailscale.policy", "Access policy", "select", options: ACCESS_POLICIES, rule: "optional", help: "Allow all gives every user identity accepted by Serve full administrator access, including users of shared devices."),
            Forms::SettingsForm::Field.new("auth.tailscale.allowed_logins", "Allowed Tailscale logins", "text", help: "Exact, case-sensitive login names, separated by commas. No wildcards.", rule: "tailscale_logins", placeholder: "alice@example.com"),
            Forms::SettingsForm::Field.new("auth.tailscale.blocked_logins", "Blocked Tailscale logins", "text", help: "Always denied, even with Allow all. Separate exact login names with commas.", rule: "tailscale_logins"),
          ], notes: ["Turn on Give the panel its own address under Tailscale, then open the panel at that address to sign in. Your own tailscale serve on the panel's machine works too, as long as Hot Dish stays on loopback.", "Only enable this when local processes are trusted. Any other proxy reaching Hot Dish must strip Tailscale identity headers from incoming requests.", "Saving access changes revokes sessions that are no longer allowed. Block all only blocks this sign-in method; password login stays available."]),
          Forms::SettingsForm::Card.new("oidc", "OpenID Connect", "Connect a user-managed identity provider such as tsidp. Approved identities get full administrator access as the Hot Dish account below, without its password or two-factor code.", [
            Forms::SettingsForm::Field.new("auth.oidc.enabled", "Enable OpenID Connect sign-in", "bool"),
            Forms::SettingsForm::Field.new("auth.oidc.issuer", "Issuer URL", "text", help: "The provider's exact HTTPS issuer, such as https://idp.your-tailnet.ts.net. Discovery is automatic.", rule: "oidc_issuer"),
            Forms::SettingsForm::Field.new("auth.oidc.client_id", "Client ID", "text"),
            Forms::SettingsForm::Field.new("auth.oidc.client_secret", "Client secret", "secret", help: "Register Hot Dish as a confidential web client. Leave blank to keep the stored secret."),
            Forms::SettingsForm::Field.new("auth.oidc.callback_url", "Callback URL", "text", help: "Register this exact URL at the provider. Use the panel's HTTPS address ending in /login/oidc/callback.", rule: "oidc_callback"),
            Forms::SettingsForm::Field.new("auth.oidc.token_auth_method", "Client authentication", "select", options: [Forms::SettingsForm::Option.new("client_secret_basic", "HTTP Basic"), Forms::SettingsForm::Option.new("client_secret_post", "Form body")], rule: "optional"),
            Forms::SettingsForm::Field.new("auth.oidc.username", "Hot Dish username", "text", help: "An existing administrator account. Password sign-in stays available.", rule: "existing_user"),
            Forms::SettingsForm::Field.new("auth.oidc.identity_claim", "Match users by", "select", options: [Forms::SettingsForm::Option.new("sub", "Subject ID (recommended for tsidp)"), Forms::SettingsForm::Option.new("email", "Verified email address")], rule: "optional", help: "Subject IDs are the provider's stable sub values. Email matching requires email_verified=true in the ID token."),
            Forms::SettingsForm::Field.new("auth.oidc.policy", "Access policy", "select", options: ACCESS_POLICIES, rule: "optional", help: "Allow all gives every authenticated identity from this provider full administrator access."),
            Forms::SettingsForm::Field.new("auth.oidc.allowed_logins", "Allowed users", "text", help: "Exact, case-sensitive subject IDs or verified email addresses, separated by commas. An empty allowlist allows nobody.", rule: "oidc_identities"),
            Forms::SettingsForm::Field.new("auth.oidc.blocked_logins", "Blocked users", "text", help: "Always denied, even with Allow all. Use the same identity type as the allowlist.", rule: "oidc_identities"),
          ], notes: ["Hot Dish does not install or manage the identity provider. Both your browser and this panel must be able to reach it.", "Register the authorization code flow with PKCE S256 and openid, profile and email scopes. ID tokens must use RS256 or ES256.", "Saving access changes revokes sessions that are no longer allowed. Changing provider credentials or identity matching signs out existing OIDC sessions. Password sessions stay available."]),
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
            s3_configured?
          when "smtp"
            !Settings.string("smtp.host").strip.empty? && !Settings.string("smtp.from").strip.empty?
          when "tailscale"
            (!Settings.string("tailscale.oauth_client_id").empty? && Settings.secret_set?("tailscale.oauth_client_secret")) || Settings.secret_set?("tailscale.auth_key")
          when "tailscale-auth"
            Hotdish::Auth::TailscaleLogin.enabled?
          when "oidc"
            Hotdish::Auth::OIDC.available?
          else
            card.fields.any? { |field| field.secret? ? Settings.secret_set?(field.key) : Settings.stored?(field.key) && !Settings.string(field.key).strip.empty? }
          end
        end

        private def s3_configured? : Bool
          !Settings.string("s3.bucket").strip.empty? && Settings.secret_set?("s3.access_key") && Settings.secret_set?("s3.secret_key")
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
