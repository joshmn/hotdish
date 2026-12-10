require "json"
require "uri"
require "../helpers"
require "../presenters/params"
require "../presenters/api"
require "../presenters/vm_presenter"
require "../../vms/systems"
require "../../vms/custom_images"
require "../../vms/host_images"

require "../controller"

module Hotdish
  module Web
    module Controllers
      class ImagesController < Controller
        PATH = "/system/images"

        def self.routes : Nil
          get PATH do |env|
            ImagesController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/systems/:id/enable" do |env|
            ImagesController.new(env).enable
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/systems/:id/disable" do |env|
            ImagesController.new(env).disable
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/systems/:id/default" do |env|
            ImagesController.new(env).make_default
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/hosts/:host_id/download" do |env|
            ImagesController.new(env).download
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/hosts/:host_id/refresh" do |env|
            ImagesController.new(env).refresh
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/hosts/:host_id/delete" do |env|
            ImagesController.new(env).delete_file
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/custom" do |env|
            ImagesController.new(env).add_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/custom/:id" do |env|
            ImagesController.new(env).edit_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "#{PATH}/custom/:id/delete" do |env|
            ImagesController.new(env).delete_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/images" do |env|
            ImagesController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/os/:id/enable" do |env|
            ImagesController.new(env).api_enable
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/os/:id/disable" do |env|
            ImagesController.new(env).api_disable
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/os/:id/default" do |env|
            ImagesController.new(env).api_default
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/hosts/:id/images" do |env|
            ImagesController.new(env).api_host_images
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/images/download" do |env|
            ImagesController.new(env).api_download
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/images/refresh" do |env|
            ImagesController.new(env).api_refresh
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/images/delete" do |env|
            ImagesController.new(env).api_delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/images/custom" do |env|
            ImagesController.new(env).api_add_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/images/custom/:id" do |env|
            ImagesController.new(env).api_edit_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/images/custom/:id/delete" do |env|
            ImagesController.new(env).api_delete_custom
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def enable : String
          switch(true)
        end

        def disable : String
          switch(false)
        end

        def download : String
          fetch(false)
        end

        def refresh : String
          fetch(true)
        end

        def api_index : String
          Api.call(context) { Presenters::ImageLibrary.library_json.to_json }
        end

        def api_enable : String
          Api.call(context) { {system: Hotdish::VMs::Systems.set_enabled(context.params.url["id"], true, actor(context))}.to_json }
        end

        def api_disable : String
          Api.call(context) { {system: Hotdish::VMs::Systems.set_enabled(context.params.url["id"], false, actor(context))}.to_json }
        end

        def api_default : String
          Api.call(context) { {system: Hotdish::VMs::Systems.set_default(context.params.url["id"], actor(context))}.to_json }
        end

        def api_host_images : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            listing = Hotdish::VMs::HostImages.listing(host)
            {host: listing.host_name, arch: listing.arch, error: listing.error, images: listing.rows}.to_json
          end
        end

        def api_download : String
          Api.call(context) { api_fetch(false) }
        end

        def api_refresh : String
          Api.call(context) { api_fetch(true) }
        end

        def api_delete : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            file = Params.text(Params.from_request(context), "file") || raise Hotdish::VMs::ValidationError.new("send file, the name of the image file to delete")
            Hotdish::VMs::HostImages.delete(host, file, actor(context))
            {ok: true}.to_json
          end
        end

        def api_add_custom : String
          Api.call(context) do
            image = Hotdish::VMs::CustomImages.add(custom_input(Params.from_request(context)), actor(context))
            context.response.status_code = 201
            {image: Presenters::ImageLibrary.custom_json(image)}.to_json
          end
        end

        def api_edit_custom : String
          Api.call(context) do
            image = Hotdish::VMs::CustomImages.find!(context.params.url["id"])
            updated = Hotdish::VMs::CustomImages.update(image, custom_input(Params.from_request(context)), actor(context))
            {image: Presenters::ImageLibrary.custom_json(updated)}.to_json
          end
        end

        def api_delete_custom : String
          Api.call(context) do
            Hotdish::VMs::CustomImages.delete(Hotdish::VMs::CustomImages.find!(context.params.url["id"]), actor(context))
            {ok: true}.to_json
          end
        end

        def custom_input(fields : Params::Fields) : Hotdish::VMs::CustomImages::Input
          Hotdish::VMs::CustomImages::Input.new(
            name: Params.text(fields, "name", "label"),
            url: Params.text(fields, "url"),
            checksum: Params.text(fields, "checksum", "sha256", "sha512"),
            arch: Params.text(fields, "arch"),
            like: Params.text(fields, "behaves_like", "like", "family")
          )
        end

        def api_fetch(refresh : Bool) : String
          host = Presenters::HostLookup.connected_host!(context.params.url["id"])
          fields = Params.from_request(context)
          os = Params.text(fields, "os", "image") || raise Hotdish::VMs::ValidationError.new("send os, the id of the image, see GET /api/v1/os")
          image = Hotdish::VMs::HostImages.image_for(host, os)
          job_id = Hotdish::VMs::HostImages.fetch(host, image, refresh, actor(context))
          context.response.status_code = 202
          {job_id: job_id, image: image.name, file: image.file_name}.to_json
        end

        def index(form : Forms::CustomImage = Forms::CustomImage.new, errors : Array(String) = [] of String) : String
          title = "Images"
          nav = "images"
          systems = Hotdish::VMs::Systems.all
          builtin = systems.reject(&.custom?)
          customs = Hotdish::VMs::CustomImages.all
          custom_users = Hotdish::VMs::CustomImages.users_by_image
          servers = Presenters::ImageLibrary.hosts
          wanted = request.query_params["host"]?.try(&.to_i64?)
          server = servers.find { |choice| choice.id == wanted } || servers.first?
          listing = server.try(&.live).try { |live| Hotdish::VMs::HostImages.listing(live) }
          context.set "scripts", "js/images.js"
          env = context
          render "src/views/system/images.ecr", "src/views/layout.ecr"
        end

        def switch(on : Bool) : String
          choice = Hotdish::VMs::Systems.set_enabled(context.params.url["id"], on, actor(context))
          redirect_with(context, "#{PATH}#systems", "success", on ? "#{choice.label} is back on the New VM form." : "#{choice.label} is off the New VM form. VMs already running it keep working.")
        rescue error : Hotdish::VMs::Error
          redirect_with(context, "#{PATH}#systems", "error", VMPresenter.sentence(error.message))
        end

        def make_default : String
          choice = Hotdish::VMs::Systems.set_default(context.params.url["id"], actor(context))
          redirect_with(context, "#{PATH}#systems", "success", "New VM now starts on #{choice.label}.")
        rescue error : Hotdish::VMs::Error
          redirect_with(context, "#{PATH}#systems", "error", VMPresenter.sentence(error.message))
        end

        def form_host : {Int64, Host?}
          id = context.params.url["host_id"]?.try(&.to_i64?) || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
          raise Hotdish::VMs::NotFoundError.new("that host doesn't exist") unless Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
          {id, Hotdish::Hosts.get?(id)}
        end

        def fetch(refresh : Bool) : String
          id, host = form_host()
          back = Presenters::ImageLibrary.host_path(id)
          return redirect_with(context, back, "error", "That host isn't connected right now.") unless host
          image = Hotdish::VMs::HostImages.image_for(host, context.params.body["os"]? || "")
          job_id = Hotdish::VMs::HostImages.fetch(host, image, refresh, actor(context))
          label = Hotdish::VMs::Images.label_for(image)
          redirect_with(context, back, "success", "#{refresh ? "Refreshing" : "Downloading"} #{label} on #{host.name} as job #{job_id}. It shows up here once the download is finished and checked.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, found_back(), "error", VMPresenter.sentence(error.message))
        end

        def delete_file : String
          id, host = form_host()
          back = Presenters::ImageLibrary.host_path(id)
          return redirect_with(context, back, "error", "That host isn't connected right now.") unless host
          file = context.params.body["file"]? || ""
          Hotdish::VMs::HostImages.delete(host, file, actor(context))
          redirect_with(context, back, "success", "Deleted #{file} from #{host.name}.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, found_back(), "error", VMPresenter.sentence(error.message))
        end

        def found_back : String
          context.params.url["host_id"]?.try(&.to_i64?).try { |id| Presenters::ImageLibrary.host_path(id) } || PATH
        end

        def add_custom : String
          fields = Params.from_form(context.params.body)
          image = Hotdish::VMs::CustomImages.add(custom_input(fields), actor(context))
          redirect_with(context, "#{PATH}#custom", "success", "Added #{Hotdish::VMs::Images.label_for(image)}. Each host downloads it when a VM there first uses it.")
        rescue error : Hotdish::VMs::Error
          body = context.params.body
          context.response.status_code = 422
          form = Forms::CustomImage.new(body["name"]? || "", body["url"]? || "", body["checksum"]? || "", body["arch"]? || "amd64", body["behaves_like"]? || "ubuntu")
          index(form, [VMPresenter.sentence(error.message)])
        end

        def edit_custom : String
          image = Hotdish::VMs::CustomImages.find!(context.params.url["id"])
          body = context.params.body
          input = Hotdish::VMs::CustomImages::Input.new(body["name"]?, body["url"]?, body["checksum"]?)
          updated = Hotdish::VMs::CustomImages.update(image, input, actor(context))
          note = updated.local_path == image.local_path ? "" : " Hosts will download it again when a VM next uses it."
          redirect_with(context, "#{PATH}#custom", "success", "Saved #{Hotdish::VMs::Images.label_for(updated)}.#{note}")
        rescue error : Hotdish::VMs::Error
          redirect_with(context, "#{PATH}#custom", "error", VMPresenter.sentence(error.message))
        end

        def delete_custom : String
          image = Hotdish::VMs::CustomImages.find!(context.params.url["id"])
          label = Hotdish::VMs::Images.label_for(image)
          Hotdish::VMs::CustomImages.delete(image, actor(context))
          redirect_with(context, "#{PATH}#custom", "success", "Deleted #{label}. Hot Dish is removing its copies from your hosts.")
        rescue error : Hotdish::VMs::Error
          redirect_with(context, "#{PATH}#custom", "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
