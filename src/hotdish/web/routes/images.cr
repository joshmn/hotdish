require "kemal"
require "json"
require "uri"
require "../helpers"
require "../presenters/params"
require "../presenters/api"
require "../presenters/vm_presenter"
require "../../vms/systems"
require "../../vms/custom_images"
require "../../vms/host_images"
require "./isos"

module Hotdish
  module Web
    module Routes
      module Images
        extend Helpers

        PATH = "/system/images"

        record CustomForm, name : String = "", url : String = "", checksum : String = "", arch : String = "amd64", like : String = "ubuntu"

        record HostChoice, id : Int64, name : String, live : Host?

        def self.draw : Nil
          get PATH do |env|
            page(env)
          end

          post "#{PATH}/systems/:id/enable" do |env|
            switch(env, true)
          end

          post "#{PATH}/systems/:id/disable" do |env|
            switch(env, false)
          end

          post "#{PATH}/systems/:id/default" do |env|
            make_default(env)
          end

          post "#{PATH}/hosts/:host_id/download" do |env|
            fetch(env, false)
          end

          post "#{PATH}/hosts/:host_id/refresh" do |env|
            fetch(env, true)
          end

          post "#{PATH}/hosts/:host_id/delete" do |env|
            delete_file(env)
          end

          post "#{PATH}/custom" do |env|
            add_custom(env)
          end

          post "#{PATH}/custom/:id" do |env|
            edit_custom(env)
          end

          post "#{PATH}/custom/:id/delete" do |env|
            delete_custom(env)
          end

          get "/api/v1/images" do |env|
            Api.call(env) { library_json.to_json }
          end

          post "/api/v1/os/:id/enable" do |env|
            Api.call(env) { {system: Hotdish::VMs::Systems.set_enabled(env.params.url["id"], true, actor(env))}.to_json }
          end

          post "/api/v1/os/:id/disable" do |env|
            Api.call(env) { {system: Hotdish::VMs::Systems.set_enabled(env.params.url["id"], false, actor(env))}.to_json }
          end

          post "/api/v1/os/:id/default" do |env|
            Api.call(env) { {system: Hotdish::VMs::Systems.set_default(env.params.url["id"], actor(env))}.to_json }
          end

          get "/api/v1/hosts/:id/images" do |env|
            Api.call(env) do
              host = Hotdish::Web::Routes::Isos.api_host(env)
              listing = Hotdish::VMs::HostImages.listing(host)
              {host: listing.host_name, arch: listing.arch, error: listing.error, images: listing.rows}.to_json
            end
          end

          post "/api/v1/hosts/:id/images/download" do |env|
            Api.call(env) { api_fetch(env, false) }
          end

          post "/api/v1/hosts/:id/images/refresh" do |env|
            Api.call(env) { api_fetch(env, true) }
          end

          post "/api/v1/hosts/:id/images/delete" do |env|
            Api.call(env) do
              host = Hotdish::Web::Routes::Isos.api_host(env)
              file = Params.text(Params.from_request(env), "file") || raise Hotdish::VMs::ValidationError.new("send file, the name of the image file to delete")
              Hotdish::VMs::HostImages.delete(host, file, actor(env))
              {ok: true}.to_json
            end
          end

          post "/api/v1/images/custom" do |env|
            Api.call(env) do
              image = Hotdish::VMs::CustomImages.add(custom_input(Params.from_request(env)), actor(env))
              env.response.status_code = 201
              {image: custom_json(image)}.to_json
            end
          end

          post "/api/v1/images/custom/:id" do |env|
            Api.call(env) do
              image = Hotdish::VMs::CustomImages.find!(env.params.url["id"])
              updated = Hotdish::VMs::CustomImages.update(image, custom_input(Params.from_request(env)), actor(env))
              {image: custom_json(updated)}.to_json
            end
          end

          post "/api/v1/images/custom/:id/delete" do |env|
            Api.call(env) do
              Hotdish::VMs::CustomImages.delete(Hotdish::VMs::CustomImages.find!(env.params.url["id"]), actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.library_json : NamedTuple
          {
            default: Hotdish::VMs::Systems.default_id,
            systems: Hotdish::VMs::Systems.all,
            custom:  custom_list,
          }
        end

        def self.custom_list : Array
          users = Hotdish::VMs::CustomImages.users_by_image
          Hotdish::VMs::CustomImages.all.map { |image| custom_json(image, users.fetch(image.id, [] of String)) }
        end

        def self.custom_json(image : Hotdish::VMs::Image, used_by : Array(String) = Hotdish::VMs::CustomImages.users(image)) : NamedTuple
          algorithm, _, hex = image.checksum.partition(':')
          {
            id:           image.name,
            name:         Hotdish::VMs::Images.label_for(image),
            url:          image.source_url,
            checksum:     hex,
            algorithm:    algorithm,
            arch:         image.arch,
            behaves_like: image.behaves_like,
            username:     image.default_username,
            enabled:      image.enabled?,
            file:         image.file_name,
            created_by:   image.created_by,
            created_at:   image.created_at,
            updated_at:   image.updated_at,
            used_by:      used_by,
          }
        end

        def self.custom_input(fields : Params::Fields) : Hotdish::VMs::CustomImages::Input
          Hotdish::VMs::CustomImages::Input.new(
            name: Params.text(fields, "name", "label"),
            url: Params.text(fields, "url"),
            checksum: Params.text(fields, "checksum", "sha256", "sha512"),
            arch: Params.text(fields, "arch"),
            like: Params.text(fields, "behaves_like", "like", "family")
          )
        end

        def self.api_fetch(env : HTTP::Server::Context, refresh : Bool) : String
          host = Hotdish::Web::Routes::Isos.api_host(env)
          fields = Params.from_request(env)
          os = Params.text(fields, "os", "image") || raise Hotdish::VMs::ValidationError.new("send os, the id of the image, see GET /api/v1/os")
          image = Hotdish::VMs::HostImages.image_for(host, os)
          job_id = Hotdish::VMs::HostImages.fetch(host, image, refresh, actor(env))
          env.response.status_code = 202
          {job_id: job_id, image: image.name, file: image.file_name}.to_json
        end

        def self.hosts : Array(HostChoice)
          Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY name", as: {Int64, String}).map do |(id, name)|
            HostChoice.new(id, name, Hotdish::Hosts.get?(id))
          end
        end

        def self.host_path(host_id : Int64) : String
          "#{PATH}?host=#{host_id}#servers"
        end

        def self.page(env : HTTP::Server::Context, form : CustomForm = CustomForm.new, errors : Array(String) = [] of String) : String
          title = "Images"
          nav = "images"
          systems = Hotdish::VMs::Systems.all
          builtin = systems.reject(&.custom?)
          customs = Hotdish::VMs::CustomImages.all
          custom_users = Hotdish::VMs::CustomImages.users_by_image
          servers = hosts
          wanted = env.params.query["host"]?.try(&.to_i64?)
          server = servers.find { |choice| choice.id == wanted } || servers.first?
          listing = server.try(&.live).try { |live| Hotdish::VMs::HostImages.listing(live) }
          env.set "scripts", "js/images.js"
          render "src/views/system/images.ecr", "src/views/layout.ecr"
        end

        def self.switch(env : HTTP::Server::Context, on : Bool) : String
          choice = Hotdish::VMs::Systems.set_enabled(env.params.url["id"], on, actor(env))
          redirect_with(env, "#{PATH}#systems", "success", on ? "#{choice.label} is back on the New VM form." : "#{choice.label} is off the New VM form. VMs already running it keep working.")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "#{PATH}#systems", "error", VMPresenter.sentence(error.message))
        end

        def self.make_default(env : HTTP::Server::Context) : String
          choice = Hotdish::VMs::Systems.set_default(env.params.url["id"], actor(env))
          redirect_with(env, "#{PATH}#systems", "success", "New VM now starts on #{choice.label}.")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "#{PATH}#systems", "error", VMPresenter.sentence(error.message))
        end

        def self.form_host(env : HTTP::Server::Context) : {Int64, Host?}
          id = env.params.url["host_id"]?.try(&.to_i64?) || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
          raise Hotdish::VMs::NotFoundError.new("that host doesn't exist") unless Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
          {id, Hotdish::Hosts.get?(id)}
        end

        def self.fetch(env : HTTP::Server::Context, refresh : Bool) : String
          id, host = form_host(env)
          back = host_path(id)
          return redirect_with(env, back, "error", "That host isn't connected right now.") unless host
          image = Hotdish::VMs::HostImages.image_for(host, env.params.body["os"]? || "")
          job_id = Hotdish::VMs::HostImages.fetch(host, image, refresh, actor(env))
          label = Hotdish::VMs::Images.label_for(image)
          redirect_with(env, back, "success", "#{refresh ? "Refreshing" : "Downloading"} #{label} on #{host.name} as job #{job_id}. It shows up here once the download is finished and checked.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, found_back(env), "error", VMPresenter.sentence(error.message))
        end

        def self.delete_file(env : HTTP::Server::Context) : String
          id, host = form_host(env)
          back = host_path(id)
          return redirect_with(env, back, "error", "That host isn't connected right now.") unless host
          file = env.params.body["file"]? || ""
          Hotdish::VMs::HostImages.delete(host, file, actor(env))
          redirect_with(env, back, "success", "Deleted #{file} from #{host.name}.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, found_back(env), "error", VMPresenter.sentence(error.message))
        end

        def self.found_back(env : HTTP::Server::Context) : String
          env.params.url["host_id"]?.try(&.to_i64?).try { |id| host_path(id) } || PATH
        end

        def self.add_custom(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          image = Hotdish::VMs::CustomImages.add(custom_input(fields), actor(env))
          redirect_with(env, "#{PATH}#custom", "success", "Added #{Hotdish::VMs::Images.label_for(image)}. Each host downloads it when a VM there first uses it.")
        rescue error : Hotdish::VMs::Error
          body = env.params.body
          env.response.status_code = 422
          form = CustomForm.new(body["name"]? || "", body["url"]? || "", body["checksum"]? || "", body["arch"]? || "amd64", body["behaves_like"]? || "ubuntu")
          page(env, form, [VMPresenter.sentence(error.message)])
        end

        def self.edit_custom(env : HTTP::Server::Context) : String
          image = Hotdish::VMs::CustomImages.find!(env.params.url["id"])
          body = env.params.body
          input = Hotdish::VMs::CustomImages::Input.new(body["name"]?, body["url"]?, body["checksum"]?)
          updated = Hotdish::VMs::CustomImages.update(image, input, actor(env))
          note = updated.local_path == image.local_path ? "" : " Hosts will download it again when a VM next uses it."
          redirect_with(env, "#{PATH}#custom", "success", "Saved #{Hotdish::VMs::Images.label_for(updated)}.#{note}")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "#{PATH}#custom", "error", VMPresenter.sentence(error.message))
        end

        def self.delete_custom(env : HTTP::Server::Context) : String
          image = Hotdish::VMs::CustomImages.find!(env.params.url["id"])
          label = Hotdish::VMs::Images.label_for(image)
          Hotdish::VMs::CustomImages.delete(image, actor(env))
          redirect_with(env, "#{PATH}#custom", "success", "Deleted #{label}. Hot Dish is removing its copies from your hosts.")
        rescue error : Hotdish::VMs::Error
          redirect_with(env, "#{PATH}#custom", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
