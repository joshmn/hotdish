require "json"
require "../controller"

module Hotdish
  module Web
    module Controllers
      class SSHKeysController < Controller
        def self.routes : Nil
          get "/system/ssh-keys" do |env|
            SSHKeysController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/ssh-keys" do |env|
            SSHKeysController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/ssh-keys/:id/remove" do |env|
            SSHKeysController.new(env).destroy
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/ssh-keys" do |env|
            SSHKeysController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/ssh-keys" do |env|
            SSHKeysController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def index : String?
          page
        end

        def create : String?
          name = (context.params.body["name"]? || "").strip
          public_key = (context.params.body["public_key"]? || "").strip
          if name.empty? || public_key.empty?
            context.response.status_code = 422
            return page("Name the key and paste its public key.", name, public_key)
          end
          begin
            key = Hotdish::SSHKeys.add(name, public_key, actor(context))
            redirect_with(context, "/system/ssh-keys", "success", "Added key #{key.name}.")
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't add ssh key: #{error.message}" }
            context.response.status_code = 422
            page(error.message || "Couldn't add that key.", name, public_key)
          end
        end

        def destroy : String?
          id = context.params.url["id"]?.try(&.to_i64?)
          key = id ? Hotdish::SSHKeys.find?(id) : nil
          unless id && key
            return redirect_with(context, "/system/ssh-keys", "error", "No key with that id.")
          end
          begin
            Hotdish::SSHKeys.remove(id, actor(context))
            redirect_with(context, "/system/ssh-keys", "success", "Removed key #{key.name}.")
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't remove ssh key: #{error.message}" }
            redirect_with(context, "/system/ssh-keys", "error", error.message || "Couldn't remove that key.")
          end
        end

        def api_index : String?
          context.response.content_type = "application/json"
          {ssh_keys: Hotdish::SSHKeys.all.map { |key| key_json(key) }}.to_json
        end

        def api_create : String
          context.response.content_type = "application/json"
          name = api_param("name")
          public_key = api_param("public_key")
          if name.empty? || public_key.empty?
            context.response.status_code = 422
            return {error: "name and public_key are both required"}.to_json
          end
          begin
            key = Hotdish::SSHKeys.add(name, public_key, actor(context))
            context.response.status_code = 201
            {ssh_key: key_json(key)}.to_json
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't add ssh key: #{error.message}" }
            context.response.status_code = 422
            {error: error.message || "couldn't add that key"}.to_json
          end
        end

        Log = ::Log.for("ssh_keys")

        private def key_time(key : Hotdish::SSHKeys::Key) : Int64
          value = key.created_at
          value.is_a?(Time) ? value.to_unix : value.to_i64
        end

        private def key_json(key : Hotdish::SSHKeys::Key) : NamedTuple
          {id: key.id, name: key.name, fingerprint: key.fingerprint, public_key: key.public_key, created_at: key_time(key)}
        end

        private def page(error : String? = nil, name : String = "", public_key : String = "") : String
          title = "SSH keys"
          nav = "ssh-keys"
          keys = Hotdish::SSHKeys.all
          env = context
          render "src/views/system/ssh_keys.ecr", "src/views/layout.ecr"
        end

        private def api_param(key : String) : String
          (context.params.body[key]? || (context.params.json.transform_values { |value| JSON::Any.new(value) }).transform_values(&.raw)[key]?.try(&.as?(String)) || "").strip
        end
      end
    end
  end
end
