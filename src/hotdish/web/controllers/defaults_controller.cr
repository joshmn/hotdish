require "../forms/defaults_form"
require "../controller"
require "../error_pages"
require "../forms/settings_form"
require "../../vms/images"
require "../../isos/rules"
require "../../host_hardening/policy"
require "../../remote/remote"
require "../../backups/schedule"
require "../../vms/limits"
require "../../snapshots/policy"
require "../presenters/api"
require "../presenters/params"
require "../../backups/store"

module Hotdish
  module Web
    module Controllers
      class DefaultsController < Controller
        include Forms::DefaultsForm

        def self.routes : Nil
          get "/system/defaults" do |env|
            DefaultsController.new(env).list
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/defaults" do |env|
            DefaultsController.new(env).update_all
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/system/defaults/:card" do |env|
            DefaultsController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/defaults/:card" do |env|
            DefaultsController.new(env).update
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/defaults/snapshots" do |env|
            DefaultsController.new(env).api_snapshots
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/defaults/snapshots" do |env|
            DefaultsController.new(env).api_update_snapshots
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          put "/api/v1/defaults/snapshots" do |env|
            DefaultsController.new(env).api_replace_snapshots
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def list : String?
          index
        end

        def update_all : String?
          save(groups)
        end

        def show : String?
          card = find_card(context.params.url["card"]?)
          card ? page(card) : ErrorPages.not_found(context)
        end

        def update : String?
          card = find_card(context.params.url["card"]?)
          card ? save([card]) : ErrorPages.not_found(context)
        end

        def api_snapshots : String?
          Api.call(context) { snapshot_defaults_json }
        end

        def api_update_snapshots : String?
          Api.call(context) { save_snapshot_defaults }
        end

        def api_replace_snapshots : String?
          Api.call(context) { save_snapshot_defaults }
        end

        private def snapshot_defaults_json : String
          {defaults: Hotdish::Snapshots::Policy.defaults}.to_json
        end

        private def save_snapshot_defaults : String
          card = snapshots_card
          given = Params.from_request(context)
          params = Forms::SettingsForm.current_values(card.fields)
          Hotdish::Snapshots::Policy::SETTINGS.each do |field, key|
            value = given[field]?
            params[key] = value if value.is_a?(String)
          end
          problems = cross_check(card.fields, params)
          problems = Forms::SettingsForm.apply(card.fields, params, actor(context), "defaults", record_values: true).errors if problems.empty?
          return Api.fail(context, 422, problems.join(" ")) unless problems.empty?
          snapshot_defaults_json
        end

        private def index(errors : Array(String) = [] of String) : String
          title = "Defaults"
          nav = "defaults"
          sections = sections(groups).map { |(id, label, cards)| {id, label, cards.map { |card| {card, status(card)} }} }
          env = context
          render "src/views/system/defaults.ecr", "src/views/layout.ecr"
        end

        private def page(card : Forms::SettingsForm::Card, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String) : String
          title = card.title
          nav = "defaults"
          values = Forms::SettingsForm.current_values(card.fields)
          values.merge!(submitted)
          secret_state = {} of String => Bool
          tabs = tabs(card.id)
          section = section_for(card.id)
          env = context
          render "src/views/system/default.ecr", "src/views/layout.ecr"
        end

        private def save(cards : Array(Forms::SettingsForm::Card)) : String?
          all = cards.flat_map(&.fields)
          back = cards.size == 1 ? path(cards.first) : "/system/defaults"
          params = Forms::SettingsForm.params_hash(context.params.body)
          problems = cross_check(all, params)
          if problems.empty?
            result = Forms::SettingsForm.apply(all, params, actor(context), "defaults", record_values: true)
            problems = result.errors unless result.ok?
          end
          unless problems.empty?
            context.response.status_code = 422
            return page(cards.first, problems, Forms::SettingsForm.submitted_values(all, params)) if cards.size == 1
            return index(problems)
          end
          result = result.not_nil!
          notes = after_save(result.changed, result.changes)
          message = result.changes.empty? ? "Nothing changed." : (["Saved."] + notes).join(" ")
          redirect_with(context, back, "success", message)
        rescue error : Remote::Error
          redirect_with(context, back || "/system/defaults", "error", sentence(error.message || "Couldn't change the port hosts connect on."))
        end
      end
    end
  end
end
