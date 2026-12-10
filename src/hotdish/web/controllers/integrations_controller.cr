require "../forms/integration_form"
require "../forms/settings_form"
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
          get "/system/integrations" do |env|
            IntegrationsController.new(env).list
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/system/integrations/:card" do |env|
            IntegrationsController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/integrations/:card" do |env|
            IntegrationsController.new(env).update
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/integrations/:card/test" do |env|
            IntegrationsController.new(env).test
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def list : String
          title = "Integrations"
          nav = "integrations"
          cards = CARDS.map { |card| {card, set_up?(card)} }
          env = context
          render "src/views/system/integrations.ecr", "src/views/layout.ecr"
        end

        def show : String?
          card = find_card(context.params.url["card"]?)
          card ? page(card) : not_found
        end

        def update : String?
          card = find_card(context.params.url["card"]?)
          return not_found unless card
          params = Forms::SettingsForm.params_hash(context.params.body)
          result = Forms::SettingsForm.apply(card.fields, params, actor(context), "integrations.#{card.id}", clear: context.params.body.fetch_all("clear[]"))
          unless result.ok?
            context.response.status_code = 422
            return page(card, result.errors, Forms::SettingsForm.submitted_values(card.fields, params))
          end
          message = result.changes.empty? ? "No changes to #{card.title}." : "Saved #{card.title}."
          redirect_with(context, path(card), "success", message)
        end

        def test : String?
          card = find_card(context.params.url["card"]?)
          return not_found unless card && card.test_label
          params = Forms::SettingsForm.params_hash(context.params.body)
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
          title = card.title
          nav = "integrations"
          values = Forms::SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          card.fields.each { |field| secret_state[field.key] = Settings.secret_set?(field.key) if field.secret? }
          context.set "scripts", card.id == "s3" ? "js/system.js js/s3.js" : "js/system.js"
          tabs = CARDS.map { |item| {item.title, path(item), item.id == card.id} }
          env = context
          render "src/views/system/integration.ecr", "src/views/layout.ecr"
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
