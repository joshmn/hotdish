require "kemal"
require "json"
require "../helpers"
require "../../vms/scripts"
require "./vms"

module Hotdish
  module Web
    module Routes
      module Scripts
        extend Helpers

        def self.draw : Nil
          get "/scripts" do |env|
            index(env)
          end

          get "/scripts/new" do |env|
            form_page(env, nil)
          end

          post "/scripts" do |env|
            create(env)
          end

          get "/scripts/:id/edit" do |env|
            edit(env)
          end

          post "/scripts/:id" do |env|
            update(env)
          end

          post "/scripts/:id/delete" do |env|
            delete(env)
          end

          get "/api/v1/scripts" do |env|
            env.response.content_type = "application/json"
            {scripts: Hotdish::VMs::Scripts.all.map { |script| script_json(script) }}.to_json
          end
        end

        def self.script_json(script : Hotdish::VMs::Script)
          {id: script.id, name: script.name, body: script.body, builtin: script.builtin?, created_at: script.created_at, updated_at: script.updated_at}
        end

        def self.script_id(env : HTTP::Server::Context) : Int64?
          env.params.url["id"]?.try(&.to_i64?)
        end

        def self.find(env : HTTP::Server::Context) : Hotdish::VMs::Script?
          id = script_id(env)
          id ? Hotdish::VMs::Scripts.find?(id) : nil
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "Startup scripts"
          nav = "scripts"
          scripts = Hotdish::VMs::Scripts.all
          render "src/views/scripts/index.ecr", "src/views/layout.ecr"
        end

        def self.form_page(env : HTTP::Server::Context, script : Hotdish::VMs::Script?, name : String = script.try(&.name) || "", body : String = script.try(&.body) || "", error : String? = nil) : String
          title = script ? "Edit #{script.name}" : "New startup script"
          nav = "scripts"
          render "src/views/scripts/form.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          name = (env.params.body["name"]? || "").strip
          body = env.params.body["body"]? || ""
          begin
            script = Hotdish::VMs::Scripts.create(name, body, actor(env))
            redirect_with(env, "/scripts", "success", "Saved #{script.name}.")
          rescue error : Hotdish::VMs::Error
            env.response.status_code = 422
            form_page(env, nil, name, body, VMPresenter.sentence(error.message))
          end
        end

        def self.edit(env : HTTP::Server::Context) : String
          script = find(env)
          return redirect_with(env, "/scripts", "error", "There's no script with that ID.") unless script
          form_page(env, script)
        end

        def self.update(env : HTTP::Server::Context) : String
          script = find(env)
          return redirect_with(env, "/scripts", "error", "There's no script with that ID.") unless script
          name = script.builtin? ? script.name : (env.params.body["name"]? || "").strip
          body = env.params.body["body"]? || ""
          begin
            saved = Hotdish::VMs::Scripts.update(script.id, name, body, actor(env))
            redirect_with(env, "/scripts", "success", "Saved #{saved.name}.")
          rescue error : Hotdish::VMs::Error
            env.response.status_code = 422
            form_page(env, script, name, body, VMPresenter.sentence(error.message))
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          script = find(env)
          return redirect_with(env, "/scripts", "error", "There's no script with that ID.") unless script
          Hotdish::VMs::Scripts.delete(script.id, actor(env))
          redirect_with(env, "/scripts", "success", "Deleted #{script.name}.")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "/scripts", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
