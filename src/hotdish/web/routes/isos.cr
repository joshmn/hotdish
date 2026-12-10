require "kemal"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/vm_presenter"
require "../../isos"
require "../../vms/iso_installs"
require "../../firewalls"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Routes
      module Isos
        extend Helpers

        Log = ::Log.for("web.isos")

        record IsoForm,
          name : String = "",
          iso_id : Int64? = nil,
          drivers_iso_id : Int64? = nil,
          system : String = "linux",
          firmware : String = "",
          tpm : String = "",
          vcpus : String = "",
          ram : String = "",
          disk : String = "",
          address : String? = nil,
          protected : Bool = true,
          firewall_ids : Array(Int64) = [] of Int64

        def self.draw : Nil
          post "/hosts/:id/isos" do |env|
            add_url(env)
          end

          post "/hosts/:id/isos/virtio" do |env|
            add_virtio(env)
          end

          post "/hosts/:id/isos/:iso_id/delete" do |env|
            delete(env)
          end

          post "/hosts/:id/iso-folder" do |env|
            save_folder(env)
          end

          get "/vms/new/iso" do |env|
            new_page(env)
          end

          post "/vms/iso" do |env|
            create(env)
          end

          post "/vms/:name/eject-iso" do |env|
            eject(env)
          end

          get "/api/v1/isos" do |env|
            Api.call(env) do
              isos = Hotdish::Isos::Repo.all_ready
              users = Hotdish::Isos::Repo.users_for(isos.map(&.id))
              {isos: isos.map { |iso| iso_json(iso, users.fetch(iso.id, [] of String)) }}.to_json
            end
          end

          get "/api/v1/hosts/:id/isos" do |env|
            Api.call(env) do
              host = api_host(env)
              listing = Hotdish::Isos.listing(host)
              users = Hotdish::Isos::Repo.users_for(listing.isos.map(&.id))
              {host: host.name, folder: listing.folder, free_bytes: listing.free_bytes, error: listing.error, isos: listing.isos.map { |iso| iso_json(iso, users.fetch(iso.id, [] of String)) }}.to_json
            end
          end

          post "/api/v1/hosts/:id/isos" do |env|
            Api.call(env) do
              host = api_host(env)
              fields = Params.from_request(env)
              url = Params.text(fields, "url") || raise Hotdish::VMs::ValidationError.new("send the url of the ISO")
              iso, job_id = Hotdish::Isos.add_url(host, url, Params.text(fields, "name"), Params.text(fields, "checksum", "sha256", "sha512"), actor(env))
              env.response.status_code = 202
              {job_id: job_id, iso: iso_json(iso)}.to_json
            end
          end

          post "/api/v1/hosts/:id/isos/virtio" do |env|
            Api.call(env) do
              iso, job_id = Hotdish::Isos.add_virtio(api_host(env), actor(env))
              env.response.status_code = 202
              {job_id: job_id, iso: iso_json(iso)}.to_json
            end
          end

          post "/api/v1/hosts/:id/isos/uploads" do |env|
            Api.call(env) do
              host = api_host(env)
              fields = Params.from_request(env)
              name = Params.text(fields, "name") || raise Hotdish::VMs::ValidationError.new("send the name of the ISO")
              size = Params.int(Params.text(fields, "size_bytes", "size"), "size_bytes") || raise Hotdish::VMs::ValidationError.new("send size_bytes")
              iso, offset = Hotdish::Isos.begin_upload(host, name, size, actor(env))
              env.response.status_code = 201
              {iso: iso_json(iso), offset: offset, chunk_bytes: IsoRules::CHUNK_BYTES}.to_json
            end
          end

          put "/api/v1/isos/:iso_id/upload" do |env|
            Api.call(env) do
              iso = api_iso(env)
              offset = env.params.query["offset"]?.try(&.to_i64?) || raise Hotdish::VMs::ValidationError.new("send the offset of this chunk in the query string")
              data = read_chunk(env)
              {offset: Hotdish::Isos.upload_chunk(iso, offset, data)}.to_json
            end
          end

          post "/api/v1/isos/:iso_id/upload/finish" do |env|
            Api.call(env) do
              iso = api_iso(env)
              fields = Params.from_request(env)
              done = Hotdish::Isos.finish_upload(iso, Params.text(fields, "sha256", "checksum"), actor(env))
              {iso: iso_json(done)}.to_json
            end
          end

          post "/api/v1/isos/:iso_id/upload/cancel" do |env|
            Api.call(env) do
              Hotdish::Isos.abort_upload(api_iso(env), actor(env))
              {ok: true}.to_json
            end
          end

          post "/api/v1/isos/:iso_id/delete" do |env|
            Api.call(env) do
              Hotdish::Isos.delete(api_iso(env), actor(env))
              {ok: true}.to_json
            end
          end

          post "/api/v1/hosts/:id/iso-folder" do |env|
            Api.call(env) do
              host = api_host(env)
              fields = Params.from_request(env)
              Hotdish::Isos.set_folder(host, Params.text(fields, "folder") || "", actor(env))
              {folder: Hotdish::Isos.folder_for(host.id)}.to_json
            end
          end

          post "/api/v1/vms/iso" do |env|
            Api.call(env) do
              params = iso_params(Params.from_request(env))
              vm, job_id = Hotdish::VMs::IsoInstalls.create(params, actor(env))
              env.response.status_code = 201
              {job_id: job_id, vm: Hotdish::Web::VMPresenter.current_json(vm)}.to_json
            end
          end

          post "/api/v1/vms/:name/eject-iso" do |env|
            Api.vm(env) do |vm|
              ejected = Hotdish::VMs::IsoInstalls.eject(vm, actor(env))
              {ejected: ejected, vm: Hotdish::Web::VMPresenter.current_json(vm)}.to_json
            end
          end
        end

        def self.iso_json(iso : Hotdish::Isos::Iso, used_by : Array(String) = Hotdish::Isos::Repo.users(iso.id)) : NamedTuple
          {
            id:         iso.id,
            host_id:    iso.host_id,
            name:       iso.name,
            size_bytes: iso.size_bytes,
            sha256:     iso.sha256,
            source:     iso.source,
            source_url: iso.source_url,
            status:     iso.status,
            job_id:     iso.job_id,
            error:      iso.error,
            created_by: iso.created_by,
            created_at: iso.created_at,
            used_by:    used_by,
          }
        end

        def self.read_chunk(env : HTTP::Server::Context) : Bytes
          body = env.request.body || raise Hotdish::VMs::ValidationError.new("the chunk has no data")
          limit = IsoRules::CHUNK_BYTES
          buffer = IO::Memory.new
          copied = IO.copy(body, buffer, limit + 1)
          raise Hotdish::VMs::ValidationError.new("chunks can't be bigger than #{limit // (1024 * 1024)} MB") if copied > limit
          raise Hotdish::VMs::ValidationError.new("the chunk has no data") if copied == 0
          buffer.to_slice
        end

        def self.api_host(env : HTTP::Server::Context) : Host
          ref = env.params.url["id"]?.try(&.strip) || ""
          id = ref.to_i64? || Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", ref, as: Int64)
          raise Hotdish::VMs::NotFoundError.new("that host doesn't exist") unless id
          Hotdish::Hosts.get?(id) || raise Hotdish::VMs::Error.new("that host isn't connected right now")
        end

        def self.api_iso(env : HTTP::Server::Context) : Hotdish::Isos::Iso
          id = env.params.url["iso_id"]?.try(&.to_i64?) || raise Hotdish::VMs::NotFoundError.new("that ISO doesn't exist")
          Hotdish::Isos::Repo.find!(id)
        end

        def self.iso_params(fields : Params::Fields) : Hotdish::VMs::IsoInstalls::Params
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

        def self.iso_ref(fields : Params::Fields, id_key : String, name_key : String, host_of : Int64? = nil) : Int64?
          raw = Params.text(fields, id_key, name_key)
          return nil if raw.nil? || raw == "none"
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

        def self.host_row(env : HTTP::Server::Context) : {Int64, Host?}?
          id = env.params.url["id"]?.try(&.to_i64?)
          return nil unless id
          return nil unless Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE id = ?", id, as: Int32)
          {id, Hotdish::Hosts.get?(id)}
        end

        def self.host_path(host_id : Int64, tab : String) : String
          "/hosts/#{host_id}/#{tab}"
        end

        def self.isos_path(host_id : Int64) : String
          host_path(host_id, "isos")
        end

        def self.add_url(env : HTTP::Server::Context) : String
          found = host_row(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          return redirect_with(env, isos_path(id), "error", "That host isn't connected right now.") unless host
          body = env.params.body
          iso, _job = Hotdish::Isos.add_url(host, body["url"]? || "", body["name"]?, body["checksum"]?, actor(env))
          redirect_with(env, isos_path(id), "success", "Downloading #{iso.name}. It's ready to use once the download finishes and checks out.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def self.add_virtio(env : HTTP::Server::Context) : String
          found = host_row(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          return redirect_with(env, isos_path(id), "error", "That host isn't connected right now.") unless host
          iso, _job = Hotdish::Isos.add_virtio(host, actor(env))
          redirect_with(env, isos_path(id), "success", "Downloading #{iso.name} from the Fedora project.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def self.delete(env : HTTP::Server::Context) : String
          found = host_row(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless found
          id = found[0]
          iso = env.params.url["iso_id"]?.try(&.to_i64?).try { |iso_id| Hotdish::Isos::Repo.find?(iso_id) }
          return redirect_with(env, isos_path(id), "error", "There's no such ISO on that host.") unless iso && iso.host_id == id
          Hotdish::Isos.delete(iso, actor(env))
          redirect_with(env, isos_path(id), "success", "Deleted #{iso.name}.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, isos_path(found.try(&.[0]) || 0_i64), "error", VMPresenter.sentence(error.message))
        end

        def self.save_folder(env : HTTP::Server::Context) : String
          found = host_row(env)
          return redirect_with(env, "/hosts", "error", "That host doesn't exist.") unless found
          id, host = found
          settings = host_path(id, "settings")
          return redirect_with(env, settings, "error", "That host isn't connected right now.") unless host
          Hotdish::Isos.set_folder(host, env.params.body["folder"]? || "", actor(env))
          redirect_with(env, settings, "success", "#{host.name} keeps new ISOs in #{Hotdish::Isos.folder_for(id)} from now on.")
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, host_path(found.try(&.[0]) || 0_i64, "settings"), "error", VMPresenter.sentence(error.message))
        end

        def self.new_page(env : HTTP::Server::Context, form : IsoForm? = nil, errors : Array(String) = [] of String) : String
          title = "New VM from an ISO"
          nav = "vms"
          hosts = VMPresenter.host_rows
          isos = Hotdish::Isos::Repo.all_ready
          host_id = env.params.query["host"]?.try(&.to_i64?) || form.try(&.iso_id).try { |id| Hotdish::Isos::Repo.find?(id).try(&.host_id) }
          with_isos = hosts.select { |host| isos.any? { |iso| iso.host_id == host.id } }
          host_id ||= with_isos.first.try(&.id) if with_isos.size == 1
          chosen = hosts.find { |host| host.id == host_id }
          host_isos = chosen ? isos.select { |iso| iso.host_id == chosen.id } : [] of Hotdish::Isos::Iso
          free_addresses, ip_truncated = chosen ? VMPresenter.free_addresses(chosen.id) : {[] of FreeAddress, false}
          firewalls = Hotdish::Firewalls::Repo.all
          systems = Hotdish::VMs::IsoInstalls::SYSTEMS
          form ||= IsoForm.new(
            name: Hotdish::VMs::NameIdeas.suggest,
            vcpus: Hotdish::Settings.int("vm.vcpus").to_s,
            ram: Params.mb_label(Hotdish::Settings.int("vm.ram_mb").to_i64),
            disk: Params.gb_label(Hotdish::Settings.int("vm.disk_gb").to_i64)
          )
          render "src/views/vms/new_iso.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          begin
            params = iso_params(fields)
            vm, _job_id = Hotdish::VMs::IsoInstalls.create(params, actor(env))
            redirect_with(env, VMPresenter.path(vm.name), "success", "Creating #{vm.name}. Once it's running, open the Console to install the system.")
          rescue error : Hotdish::VMs::CapacityError
            env.response.status_code = 409
            new_page(env, form_from(fields), error.reasons.map { |reason| VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM from an ISO: #{error.message}" }
            env.response.status_code = Api.status_for(error)
            new_page(env, form_from(fields), [VMPresenter.sentence(error.message)])
          end
        end

        def self.form_from(fields : Params::Fields) : IsoForm
          IsoForm.new(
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

        def self.eject(env : HTTP::Server::Context) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(env, "/vms", "error", "No VM is called #{name}.") unless vm
          ejected = Hotdish::VMs::IsoInstalls.eject(vm, actor(env))
          message = ejected.empty? ? "The CD drive was already empty. #{vm.name} boots from its disk now." : "Ejected #{ejected.map { |path| File.basename(path) }.join(" and ")}. #{vm.name} boots from its disk now."
          redirect_with(env, VMPresenter.path(vm.name), "success", message)
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, VMPresenter.path(env.params.url["name"]), "error", VMPresenter.sentence(error.message))
        end
      end
    end
  end
end
