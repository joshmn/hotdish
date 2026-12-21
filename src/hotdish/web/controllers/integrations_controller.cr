require "../forms/integration_form"
require "../forms/backup_destinations"
require "../presenters/s3_fields"
require "../forms/settings_form"
require "../forms/external_login_form"
require "uri"
require "../controller"
require "../error_pages"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../s3/providers"
require "../../guest_integrations"

module Hotdish
  module Web
    module Controllers
      class IntegrationsController < Controller
        include Forms::IntegrationForm

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/system/integrations", IntegrationsController, :list
            route :head, "/system/integrations", IntegrationsController, :list
            route :get, "/system/integrations/:card", IntegrationsController, :show
            route :head, "/system/integrations/:card", IntegrationsController, :show
            route :post, "/system/integrations/:card", IntegrationsController, :update
            route :post, "/system/integrations/:card/test", IntegrationsController, :test
          end
        end

        def list : String
          title = "Integrations"
          nav = "integrations"
          destinations_ready = !Backups::Destinations.choices.empty?
          cards = CARDS.map { |card| {card, set_up?(card), path(card)} }
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/integrations.ecr"
        end

        DESTINATIONS = "/system/integrations/destinations"

        private def destinations_page : String
          context.response.headers["Cache-Control"] = "no-store"
          if test_id = request.query_params["speed_status"]?.try(&.to_i64?)
            speed = Hotdish.application.speed_tests.result(test_id)
            return render "system/_speed_status.ecr", layout: false
          end
          title = "Backup destinations"
          nav = "integrations"
          choices = Backups::Destinations.choices
          speed_test_sizes = Backups::SpeedTests::SIZES
          speeds = choices.to_h { |choice| {choice.id, Hotdish.application.speed_tests.result(choice.id)} }
          context.page.scripts = "js/system.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/destinations.ecr"
        end

        private def save_destinations : String?
          form = RequestData.form(context)
          message = Forms::BackupDestinations.apply(form, actor(context))
          location = DESTINATIONS
          if {"speed_test", "cancel_speed_test"}.includes?(form["operation"]?)
            location += "#speed-#{form["id"].to_i64}"
          end
          redirect_with(context, location, "success", message)
        rescue ex : Backups::Error | S3::Error | URI::Error | IO::Error
          redirect_with(context, DESTINATIONS, "danger", ex.message || "Couldn't update the destination.")
        end

        def show : String?
          return destinations_page if request.matched_route.params["card"]? == "destinations"
          card = find_card(request.matched_route.params["card"]?)
          card ? page(card) : not_found
        end

        def update : String?
          return save_destinations if request.matched_route.params["card"]? == "destinations"
          card = find_card(request.matched_route.params["card"]?)
          return not_found unless card
          params = Forms::SettingsForm.params_hash(RequestData.form(context))
          problems = Forms::ExternalLoginForm.errors(card.id, params, RequestData.form(context).fetch_all("clear[]"))
          unless problems.empty?
            context.response.status_code = 422
            return page(card, problems, Forms::SettingsForm.submitted_values(card.fields, params))
          end
          result = Forms::SettingsForm.apply(card.fields, params, actor(context), "integrations.#{card.id}", clear: RequestData.form(context).fetch_all("clear[]"))
          unless result.ok?
            context.response.status_code = 422
            return page(card, result.errors, Forms::SettingsForm.submitted_values(card.fields, params))
          end
          Hotdish::Auth::Sessions.revoke_disallowed_external if Forms::ExternalLoginForm.provider(card.id)
          Hotdish::Tailscale::PanelNode.wake if card.id == "tailscale"
          message = result.changes.empty? ? "No changes to #{card.title}." : "Saved #{card.title}."
          redirect_with(context, path(card), "success", message)
        end

        def test : String?
          card = find_card(request.matched_route.params["card"]?)
          return not_found unless card && card.test_label
          params = Forms::SettingsForm.params_hash(RequestData.form(context))
          overrides, typed_secrets, problems = test_values(card, params)
          ok, message = if problems.empty?
                          Settings.with_overrides(overrides) { perform_test(card.id) }
                        else
                          {false, problems.join(", ")}
                        end
          message = Shell.redact(Forms::SettingsForm.redact(message), typed_secrets)[0, 600]
          Hotdish::Audit.record("integration.test", actor(context), target: card.id, details: {ok: ok, unsaved: !overrides.empty?}, result: ok ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          if json_request?
            context.response.content_type = "application/json"
            return {ok: ok, message: message}.to_json
          end
          page(card, submitted: Forms::SettingsForm.submitted_values(card.fields, params), test_result: {ok, message})
        end

        private def page(card : Forms::SettingsForm::Card, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String, test_result : {Bool, String}? = nil) : String
          card_path = path(card)
          title = card.title
          nav = "integrations"
          values = Forms::SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          card.fields.each { |field| secret_state[field.key] = Settings.secret_set?(field.key) if field.secret? }
          context.page.scripts = card.id == "s3" ? "js/system.js js/s3.js" : "js/system.js"
          s3 = card.id == "s3" ? Presenters::S3Fields.build(card, values) : nil
          panel_node = card.id == "tailscale" ? Hotdish::Tailscale::PanelNode.state : nil
          tabs = CARDS.map { |item| {item.title, path(item), item.id == card.id} }
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/integration.ecr"
        end

        private def json_request? : Bool
          context.request.headers["Accept"]?.try(&.includes?("application/json")) || false
        end

        private def not_found : String
          ErrorPages.not_found(context)
        end
      end
    end
  end
end
