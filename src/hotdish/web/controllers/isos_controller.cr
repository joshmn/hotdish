require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/vm_presenter"
require "../../isos"
require "../../vms/iso_installs"
require "../../firewalls"

require "../controller"

module Hotdish
  module Web
    module Controllers
      class IsosController < Controller
        Log = ::Log.for("web.isos")

        def self.routes : Nil
          post "/hosts/:id/isos" do |env|
            IsosController.new(env).add_url
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/isos/virtio" do |env|
            IsosController.new(env).add_virtio
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/isos/:iso_id/delete" do |env|
            IsosController.new(env).delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/iso-folder" do |env|
            IsosController.new(env).save_folder
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/vms/new/iso" do |env|
            IsosController.new(env).new
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/iso" do |env|
            IsosController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/eject-iso" do |env|
            IsosController.new(env).eject
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/isos" do |env|
            IsosController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/hosts/:id/isos" do |env|
            IsosController.new(env).api_host_isos
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/isos" do |env|
            IsosController.new(env).api_add_url
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/isos/virtio" do |env|
            IsosController.new(env).api_add_virtio
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/isos/uploads" do |env|
            IsosController.new(env).api_begin_upload
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          put "/api/v1/isos/:iso_id/upload" do |env|
            IsosController.new(env).api_upload_chunk
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/isos/:iso_id/upload/finish" do |env|
            IsosController.new(env).api_finish_upload
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/isos/:iso_id/upload/cancel" do |env|
            IsosController.new(env).api_cancel_upload
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/isos/:iso_id/delete" do |env|
            IsosController.new(env).api_delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/iso-folder" do |env|
            IsosController.new(env).api_save_folder
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/iso" do |env|
            IsosController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/eject-iso" do |env|
            IsosController.new(env).api_eject
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def api_index : String
          Api.call(context) do
            isos = Hotdish::Isos::Repo.all_ready
            users = Hotdish::Isos::Repo.users_for(isos.map(&.id))
            {isos: isos.map { |iso| Presenters::Iso.to_json_hash(iso, users.fetch(iso.id, [] of String)) }}.to_json
          end
        end

        def api_host_isos : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            listing = Hotdish::Isos.listing(host)
            users = Hotdish::Isos::Repo.users_for(listing.isos.map(&.id))
            {host: host.name, folder: listing.folder, free_bytes: listing.free_bytes, error: listing.error, isos: listing.isos.map { |iso| Presenters::Iso.to_json_hash(iso, users.fetch(iso.id, [] of String)) }}.to_json
          end
        end

        def api_add_url : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            fields = Params.from_request(context)
            url = Params.text(fields, "url") || raise Hotdish::VMs::ValidationError.new("send the url of the ISO")
            iso, job_id = Hotdish::Isos.add_url(host, url, Params.text(fields, "name"), Params.text(fields, "checksum", "sha256", "sha512"), actor(context))
            context.response.status_code = 202
            {job_id: job_id, iso: Presenters::Iso.to_json_hash(iso)}.to_json
          end
        end

        def api_add_virtio : String
          Api.call(context) do
            iso, job_id = Hotdish::Isos.add_virtio(Presenters::HostLookup.connected_host!(context.params.url["id"]), actor(context))
            context.response.status_code = 202
            {job_id: job_id, iso: Presenters::Iso.to_json_hash(iso)}.to_json
          end
        end

        def api_begin_upload : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            fields = Params.from_request(context)
            name = Params.text(fields, "name") || raise Hotdish::VMs::ValidationError.new("send the name of the ISO")
            size = Params.int(Params.text(fields, "size_bytes", "size"), "size_bytes") || raise Hotdish::VMs::ValidationError.new("send size_bytes")
            iso, offset = Hotdish::Isos.begin_upload(host, name, size, actor(context))
            context.response.status_code = 201
            {iso: Presenters::Iso.to_json_hash(iso), offset: offset, chunk_bytes: IsoRules::CHUNK_BYTES}.to_json
          end
        end

        def api_upload_chunk : String
          Api.call(context) do
            iso = api_iso()
            offset = request.query_params["offset"]?.try(&.to_i64?) || raise Hotdish::VMs::ValidationError.new("send the offset of this chunk in the query string")
            data = read_chunk()
            {offset: Hotdish::Isos.upload_chunk(iso, offset, data)}.to_json
          end
        end

        def api_finish_upload : String
          Api.call(context) do
            iso = api_iso()
            fields = Params.from_request(context)
            done = Hotdish::Isos.finish_upload(iso, Params.text(fields, "sha256", "checksum"), actor(context))
            {iso: Presenters::Iso.to_json_hash(done)}.to_json
          end
        end

        def api_cancel_upload : String
          Api.call(context) do
            Hotdish::Isos.abort_upload(api_iso(), actor(context))
            {ok: true}.to_json
          end
        end

        def api_delete : String
          Api.call(context) do
            Hotdish::Isos.delete(api_iso(), actor(context))
            {ok: true}.to_json
          end
        end

        def api_save_folder : String
          Api.call(context) do
            host = Presenters::HostLookup.connected_host!(context.params.url["id"])
            fields = Params.from_request(context)
            Hotdish::Isos.set_folder(host, Params.text(fields, "folder") || "", actor(context))
            {folder: Hotdish::Isos.folder_for(host.id)}.to_json
          end
        end

        def api_create : String
          Api.call(context) do
            params = iso_params(Params.from_request(context))
            vm, job_id = Hotdish::VMs::IsoInstalls.create(params, actor(context))
            context.response.status_code = 201
            {job_id: job_id, vm: VMPresenter.current_json(vm)}.to_json
          end
        end

        def api_eject : String
          Api.vm(context) do |vm|
            ejected = Hotdish::VMs::IsoInstalls.eject(vm, actor(context))
            {ejected: ejected, vm: VMPresenter.current_json(vm)}.to_json
          end
        end

        def read_chunk : Bytes
          body = context.request.body || raise Hotdish::VMs::ValidationError.new("the chunk has no data")
          limit = IsoRules::CHUNK_BYTES
          buffer = IO::Memory.new
          copied = IO.copy(body, buffer, limit + 1)
          raise Hotdish::VMs::ValidationError.new("chunks can't be bigger than #{limit // (1024 * 1024)} MB") if copied > limit
          raise Hotdish::VMs::ValidationError.new("the chunk has no data") if copied == 0
          buffer.to_slice
        end

        def api_iso : Hotdish::Isos::Iso
          id = context.params.url["iso_id"]?.try(&.to_i64?) || raise Hotdish::VMs::NotFoundError.new("that ISO doesn't exist")
          Hotdish::Isos::Repo.find!(id)
        end

        def iso_params(fields : Params::Fields) : Hotdish::VMs::IsoInstalls::Params
          iso_id = iso_ref(fields, "iso_id", "iso") || raise Hotdish::VMs::ValidationError.new("say which ISO to install from")
          tpm = Params.text(fields, "tpm").try { |raw| raw == "auto" ? nil : Params.bool(raw, false) }
          Hotdish::VMs::IsoInstalls::Params.new(
            name: Params.text(fields, "name") || "",
            iso_id: iso_id,
            drivers_iso_id: iso_ref(fields, "drivers_iso_id", "drivers", host_of: iso_id),
            vcpus: Params.int32(Params.text(fields, "vcpus", "cpu", "cpus"), "vCPUs") || Hotdish::Settings.int("vm.vcpus"),
            ram_mb: Params.ram_mb(Params.text(fields, "ram_mb", "ram")) || Hotdish::Settings.int("vm.ram_mb").to_i64,
            disk_gb: Params.disk_gb(Params.text(fields, "disk_gb", "disk")) || Hotdish::Settings.int("vm.disk_gb").to_i64,
            system: Params.text(fields, "system") || "linux",
            address: Params.address(fields),
            firmware: Params.text(fields, "firmware").try { |raw| raw == "auto" ? nil : raw },
            tpm: tpm,
            protected: Params.bool_or(Params.text(fields, "protected"), true),
            firewall_ids: Params.firewall_ids(fields)
          )
        end

        def iso_ref(fields : Params::Fields, id_key : String, name_key : String, host_of : Int64? = nil) : Int64?
          raw = Params.text(fields, id_key, name_key)
          return if raw.nil? || raw == "none"
          return raw.to_i64 if raw.to_i64?
          matches = Hotdish::Isos::Repo.all_ready.select { |iso| iso.name == raw }
          if owner = host_of.try { |id| Hotdish::Isos::Repo.find?(id).try(&.host_id) }
            matches = matches.select { |iso| iso.host_id == owner }
          elsif host = Params.host_id(fields)
            matches = matches.select { |iso| iso.host_id == host }
          end
          raise Hotdish::VMs::ValidationError.new("there's no ready ISO called #{raw}") if matches.empty?
          raise Hotdish::VMs::ValidationError.new("#{raw} is on more than one host, so say which host") if matches.size > 1
          matches.first.id
        end

        def host_row : {Int64, Host?}?
          id = context.params.url["id"]?.try(&.to_i64?)
          return unless id
          return unless Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE id = ?", id, as: Int32)
          {id, Hotdish::Hosts.get?(id)}
        end

        def host_path(host_id : Int64, tab : String) : String
          "/hosts/#{host_id}/#{tab}"
        end

        def isos_path(host_id : Int64) : String
          host_path(host_id, "isos")
        end

        def add_url : String
          found = host_row()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          return redirect_with(context, isos_path(id), "error", "That host isn't connected right now.") unless host
          body = context.params.body
          iso, _job = Hotdish::Isos.add_url(host, body["url"]? || "", body["name"]?, body["checksum"]?, actor(context))
          redirect_with(context, isos_path(id), "success", "Downloading #{iso.name}. It's ready to use once the download finishes and checks out.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def add_virtio : String
          found = host_row()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          return redirect_with(context, isos_path(id), "error", "That host isn't connected right now.") unless host
          iso, _job = Hotdish::Isos.add_virtio(host, actor(context))
          redirect_with(context, isos_path(id), "success", "Downloading #{iso.name} from the Fedora project.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def delete : String
          found = host_row()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless found
          id = found[0]
          iso = context.params.url["iso_id"]?.try(&.to_i64?).try { |iso_id| Hotdish::Isos::Repo.find?(iso_id) }
          return redirect_with(context, isos_path(id), "error", "There's no such ISO on that host.") unless iso && iso.host_id == id
          Hotdish::Isos.delete(iso, actor(context))
          redirect_with(context, isos_path(id), "success", "Deleted #{iso.name}.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def save_folder : String
          found = host_row()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          settings = host_path(id, "settings")
          return redirect_with(context, settings, "error", "That host isn't connected right now.") unless host
          Hotdish::Isos.set_folder(host, context.params.body["folder"]? || "", actor(context))
          redirect_with(context, settings, "success", "#{host.name} keeps new ISOs in #{Hotdish::Isos.folder_for(id)} from now on.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, host_path(found.try(&.[0]) || 0_i64, "settings"), "error", VMPresenter.sentence(error.message))
        end

        def new(form : Forms::IsoInstall? = nil, errors : Array(String) = [] of String) : String
          title = "New VM from an ISO"
          nav = "vms"
          hosts = VMPresenter.host_rows
          isos = Hotdish::Isos::Repo.all_ready
          host_id = request.query_params["host"]?.try(&.to_i64?) || form.try(&.iso_id).try { |id| Hotdish::Isos::Repo.find?(id).try(&.host_id) }
          with_isos = hosts.select { |host| isos.any? { |iso| iso.host_id == host.id } }
          host_id ||= with_isos.first.try(&.id) if with_isos.size == 1
          chosen = hosts.find { |host| host.id == host_id }
          host_isos = chosen ? isos.select { |iso| iso.host_id == chosen.id } : [] of Hotdish::Isos::Iso
          free_addresses, ip_truncated = chosen ? VMPresenter.free_addresses(chosen.id) : {[] of FreeAddress, false}
          firewalls = Hotdish::Firewalls::Repo.all
          systems = Hotdish::VMs::IsoInstalls::SYSTEMS
          form ||= Forms::IsoInstall.new(
            name: Hotdish::VMs::NameIdeas.suggest,
            vcpus: Hotdish::Settings.int("vm.vcpus").to_s,
            ram: Params.mb_label(Hotdish::Settings.int("vm.ram_mb").to_i64),
            disk: Params.gb_label(Hotdish::Settings.int("vm.disk_gb").to_i64)
          )
          env = context
          render "src/views/vms/new_iso.ecr", "src/views/layout.ecr"
        end

        def create : String
          fields = Params.from_form(context.params.body)
          begin
            params = iso_params(fields)
            vm, _job_id = Hotdish::VMs::IsoInstalls.create(params, actor(context))
            redirect_with(context, VMPresenter.path(vm.name), "success", "Creating #{vm.name}. Once it's running, open the Console to install the system.")
          rescue error : Hotdish::VMs::CapacityError
            context.response.status_code = 409
            new(form_from(fields), error.reasons.map { |reason| VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM from an ISO: #{error.message}" }
            context.response.status_code = Api.status_for(error)
            new(form_from(fields), [VMPresenter.sentence(error.message)])
          end
        end

        def form_from(fields : Params::Fields) : Forms::IsoInstall
          Forms::IsoInstall.new(
            name: Params.text(fields, "name") || "",
            iso_id: Params.text(fields, "iso_id").try(&.to_i64?),
            drivers_iso_id: Params.text(fields, "drivers_iso_id").try(&.to_i64?),
            system: Params.text(fields, "system") || "linux",
            firmware: Params.text(fields, "firmware") || "",
            tpm: Params.text(fields, "tpm") || "",
            vcpus: Params.text(fields, "vcpus") || "",
            ram: Params.text(fields, "ram") || "",
            disk: Params.text(fields, "disk") || "",
            address: Params.text(fields, "address_mode") == "pick" ? Params.text(fields, "address") : nil,
            protected: Params.bool(Params.text(fields, "protected"), true),
            firewall_ids: (Params.list(fields, "firewall_ids") || [] of String).compact_map(&.to_i64?)
          )
        end

        def eject : String
          name = context.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(context, "/vms", "error", "No VM is called #{name}.") unless vm
          ejected = Hotdish::VMs::IsoInstalls.eject(vm, actor(context))
          message = ejected.empty? ? "The CD drive was already empty. #{vm.name} boots from its disk now." : "Ejected #{ejected.map { |path| File.basename(path) }.join(" and ")}. #{vm.name} boots from its disk now."
          redirect_with(context, VMPresenter.path(vm.name), "success", message)
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, VMPresenter.path(context.params.url["name"]), "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
