require "kemal"
require "json"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module SSHKeys
        extend Helpers

        Log = ::Log.for("ssh_keys")

        def self.draw : Nil
          get "/system/ssh-keys" do |env|
            page(env)
          end

          post "/system/ssh-keys" do |env|
            add(env)
          end

          post "/system/ssh-keys/:id/remove" do |env|
            remove(env)
          end

          get "/api/v1/ssh-keys" do |env|
            env.response.content_type = "application/json"
            {ssh_keys: Hotdish::SSHKeys.all.map { |key| key_json(key) }}.to_json
          end

          post "/api/v1/ssh-keys" do |env|
            api_add(env)
          end
        end

        def self.key_time(key) : Int64
          value = key.created_at
          value.is_a?(Time) ? value.to_unix : value.to_i64
        end

        def self.key_json(key)
          {id: key.id, name: key.name, fingerprint: key.fingerprint, public_key: key.public_key, created_at: key_time(key)}
        end

        def self.page(env : HTTP::Server::Context, error : String? = nil, name : String = "", public_key : String = "") : String
          title = "SSH keys"
          nav = "ssh-keys"
          keys = Hotdish::SSHKeys.all
          render "src/views/system/ssh_keys.ecr", "src/views/layout.ecr"
        end

        def self.add(env : HTTP::Server::Context) : String?
          name = (env.params.body["name"]? || "").strip
          public_key = (env.params.body["public_key"]? || "").strip
          if name.empty? || public_key.empty?
            env.response.status_code = 422
            return page(env, "Name the key and paste its public key.", name, public_key)
          end
          begin
            key = Hotdish::SSHKeys.add(name, public_key, actor(env))
            redirect_with(env, "/system/ssh-keys", "success", "Added key #{key.name}.")
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't add ssh key: #{error.message}" }
            env.response.status_code = 422
            page(env, error.message || "That key could not be added.", name, public_key)
          end
        end

        def self.remove(env : HTTP::Server::Context) : String?
          id = env.params.url["id"]?.try(&.to_i64?)
          key = id ? Hotdish::SSHKeys.find?(id) : nil
          unless id && key
            return redirect_with(env, "/system/ssh-keys", "error", "No key with that id.")
          end
          begin
            Hotdish::SSHKeys.remove(id, actor(env))
            redirect_with(env, "/system/ssh-keys", "success", "Removed key #{key.name}.")
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't remove ssh key: #{error.message}" }
            redirect_with(env, "/system/ssh-keys", "error", error.message || "That key could not be removed.")
          end
        end

        def self.api_param(env : HTTP::Server::Context, key : String) : String
          (env.params.body[key]? || env.params.json[key]?.try(&.as?(String)) || "").strip
        end

        def self.api_add(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          name = api_param(env, "name")
          public_key = api_param(env, "public_key")
          if name.empty? || public_key.empty?
            env.response.status_code = 422
            return {error: "name and public_key are both required"}.to_json
          end
          begin
            key = Hotdish::SSHKeys.add(name, public_key, actor(env))
            env.response.status_code = 201
            {ssh_key: key_json(key)}.to_json
          rescue error : Hotdish::SSHKeys::Error
            Log.warn { "couldn't add ssh key: #{error.message}" }
            env.response.status_code = 422
            {error: error.message || "that key could not be added"}.to_json
          end
        end
      end
    end
  end
end
