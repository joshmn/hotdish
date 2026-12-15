require "../presenters/private_network_listing"
require "../controller"
require "../presenters/job_row"
require "json"
require "uri"
require "../helpers"
require "../api"
require "../presenters/vm_presenter"
require "../pages"
require "../presenters/job_text"
require "../presenters/job_subjects"
require "../../private_networks"

module Hotdish
  module Web
    module Controllers
      class PrivateNetworksController < Controller
        Log = ::Log.for("web.private_networks")

        PATH = "/network/private"

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/network/private", Hotdish::Web::Controllers::PrivateNetworksController, :index
            route :head, "/network/private", Hotdish::Web::Controllers::PrivateNetworksController, :index
            route :post, "/network/private", Hotdish::Web::Controllers::PrivateNetworksController, :create
            route :get, "/network/private/:id", Hotdish::Web::Controllers::PrivateNetworksController, :show
            route :head, "/network/private/:id", Hotdish::Web::Controllers::PrivateNetworksController, :show
            route :post, "/network/private/:id/members", Hotdish::Web::Controllers::PrivateNetworksController, :add_members
            route :post, "/network/private/:id/members/:vm/remove", Hotdish::Web::Controllers::PrivateNetworksController, :remove_member
            route :post, "/network/private/:id/delete", Hotdish::Web::Controllers::PrivateNetworksController, :delete
            route :post, "/vms/:name/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :vm_join
            route :post, "/vms/:name/private-networks/:id/remove", Hotdish::Web::Controllers::PrivateNetworksController, :vm_leave
            route :get, "/api/v1/vms/:name/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_vm_memberships
            route :head, "/api/v1/vms/:name/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_vm_memberships
            route :post, "/api/v1/vms/:name/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_vm_join
            route :post, "/api/v1/vms/:name/private-networks/:id/remove", Hotdish::Web::Controllers::PrivateNetworksController, :api_vm_leave
            route :get, "/api/v1/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_index
            route :head, "/api/v1/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_index
            route :post, "/api/v1/private-networks", Hotdish::Web::Controllers::PrivateNetworksController, :api_create
            route :get, "/api/v1/private-networks/:id", Hotdish::Web::Controllers::PrivateNetworksController, :api_show
            route :head, "/api/v1/private-networks/:id", Hotdish::Web::Controllers::PrivateNetworksController, :api_show
            route :post, "/api/v1/private-networks/:id/members", Hotdish::Web::Controllers::PrivateNetworksController, :api_add_members
            route :post, "/api/v1/private-networks/:id/members/:vm/remove", Hotdish::Web::Controllers::PrivateNetworksController, :api_remove_member
            route :post, "/api/v1/private-networks/:id/delete", Hotdish::Web::Controllers::PrivateNetworksController, :api_delete
          end
        end

        def api_vm_memberships : String
          Api.call(context) do
            vm = find_vm_named!()
            {private_networks: memberships_json(vm)}.to_json
          end
        end

        def api_vm_join : String
          Api.call(context) do
            vm = find_vm_named!()
            network_id = number("network_id") || raise Hotdish::PrivateNetworks::ValidationError.new("network_id must be a number")
            network = Hotdish::PrivateNetworks::Repo.find!(network_id)
            response.status_code = 202
            {job_id: Hotdish::PrivateNetworks::Service.join(network, vm, actor(context))}.to_json
          end
        end

        def api_vm_leave : String
          Api.call(context) do
            vm = find_vm_named!()
            response.status_code = 202
            {job_id: Hotdish::PrivateNetworks::Service.leave(find!(), vm, actor(context))}.to_json
          end
        end

        def api_index : String
          Api.call(context) { {private_networks: Presenters::PrivateNetworkListing.groups.flat_map(&.networks).map { |row| network_json(row) }}.to_json }
        end

        def api_create : String
          Api.call(context) do
            host_id = number("host_id") || raise Hotdish::PrivateNetworks::ValidationError.new("host_id must be a number")
            network = Hotdish::PrivateNetworks::Service.create(host_id, text("name") || "", actor(context))
            response.status_code = 201
            {private_network: network_json(Presenters::PrivateNetworkListing.row_for(network))}.to_json
          end
        end

        def api_show : String
          Api.call(context) { {private_network: network_json(Presenters::PrivateNetworkListing.row_for(find!()))}.to_json }
        end

        def api_add_members : String
          Api.call(context) do
            network = find!()
            jobs, errors = join_all(network, vm_refs(), actor(context))
            raise Hotdish::PrivateNetworks::ValidationError.new("pick at least one VM") if jobs.empty? && errors.empty?
            raise Hotdish::PrivateNetworks::RefusedError.new(errors.first[1]) if jobs.empty?
            response.status_code = 202
            {jobs: jobs.map { |(name, job_id)| {vm: name, job_id: job_id} }, errors: errors.map { |(name, message)| {vm: name, error: message} }}.to_json
          end
        end

        def api_remove_member : String
          Api.call(context) do
            network = find!()
            vm = find_vm!()
            {job_id: Hotdish::PrivateNetworks::Service.leave(network, vm, actor(context))}.to_json
          end
        end

        def api_delete : String
          Api.call(context) do
            network = find!()
            raise Hotdish::PrivateNetworks::ValidationError.new("type the network's name to confirm") unless text("confirm_name") == network.name
            {job_id: Hotdish::PrivateNetworks::Service.delete(network, actor(context))}.to_json
          end
        end

        def sentence(message : String?) : String
          Presenters::VMPresenter.sentence(message || "that failed")
        end

        def text(key : String) : String?
          value = RequestData.json(context)[key]?
          raw = value.try(&.as_s?) || RequestData.form(context)[key]?
          raw.try(&.strip).presence
        end

        def number(key : String) : Int64?
          case value = RequestData.json(context)[key]?.try(&.raw)
          when Int64  then value
          when String then value.strip.to_i64?
          else             RequestData.form(context)[key]?.try(&.strip.to_i64?)
          end
        end

        def vm_refs : Array(String)
          refs = [] of String
          if value = RequestData.json(context)["vm_ids"]?.try(&.as_a?)
            value.each { |item| refs << item.to_s }
          end
          if value = RequestData.json(context)["vms"]?.try(&.as_a?)
            value.each { |item| refs << item.to_s }
          end
          refs.concat(RequestData.form(context).fetch_all("vm_ids[]"))
          refs.concat(RequestData.form(context).fetch_all("vm_ids"))
          refs.map(&.strip).reject(&.empty?).uniq!
        end

        def resolve_vm(ref : String) : Hotdish::VMs::VM?
          Hotdish::VMs::Repo.find_by_name?(ref) || ref.to_i64?.try { |id| Hotdish::VMs::Repo.find?(id) }
        end

        def find : Hotdish::PrivateNetworks::Network?
          request.matched_route.params["id"]?.try(&.to_i64?).try { |id| Hotdish::PrivateNetworks::Repo.find?(id) }
        end

        def find! : Hotdish::PrivateNetworks::Network
          find() || raise Hotdish::PrivateNetworks::NotFoundError.new("no private network with that ID")
        end

        def find_vm! : Hotdish::VMs::VM
          ref = request.matched_route.params["vm"]? || ""
          resolve_vm(URI.decode(ref)) || raise Hotdish::VMs::NotFoundError.new("no VM named #{ref}")
        end

        def find_vm_named! : Hotdish::VMs::VM
          name = request.matched_route.params["name"]? || ""
          Hotdish::VMs::Repo.find_by_name?(name) || raise Hotdish::VMs::NotFoundError.new("no VM named #{name}")
        end

        def memberships_json(vm : Hotdish::VMs::VM) : Array(NamedTuple(id: Int64, name: String, cidr: String, address: String, mac: String, interface: String))
          Hotdish::PrivateNetworks::Repo.memberships(vm.id).compact_map do |member|
            Hotdish::PrivateNetworks::Repo.find?(member.network_id).try do |network|
              {id: network.id, name: network.name, cidr: network.cidr, address: member.address, mac: member.mac, interface: network.interface}
            end
          end
        end

        def vm_path(vm : Hotdish::VMs::VM) : String
          "/vms/#{URI.encode_path_segment(vm.name)}/network"
        end

        def vm_join : String
          vm = Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"]? || "")
          return redirect_with(context, "/vms", "error", "No VM with that name.") unless vm
          network = number("network_id").try { |id| Hotdish::PrivateNetworks::Repo.find?(id) }
          return redirect_with(context, vm_path(vm), "error", "Pick a private network to join.") unless network
          begin
            job_id = Hotdish::PrivateNetworks::Service.join(network, vm, actor(context))
            redirect_with(context, vm_path(vm), "success", "Adding #{vm.name} to #{network.name} (job #{job_id}). Its private address shows up in a few seconds.")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(context, vm_path(vm), "error", sentence(error.message))
          end
        end

        def vm_leave : String
          vm = Hotdish::VMs::Repo.find_by_name?(request.matched_route.params["name"]? || "")
          return redirect_with(context, "/vms", "error", "No VM with that name.") unless vm
          network = find()
          return redirect_with(context, vm_path(vm), "error", "There's no private network with that ID.") unless network
          begin
            job_id = Hotdish::PrivateNetworks::Service.leave(network, vm, actor(context))
            redirect_with(context, vm_path(vm), "success", "Taking #{vm.name} off #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(context, vm_path(vm), "error", sentence(error.message))
          end
        end

        def network_json(row : Presenters::PrivateNetworkListing::NetworkRow) : NamedTuple
          network = row.network
          host_name = Presenters::PrivateNetworkListing.hosts.find { |host| host.id == network.host_id }.try(&.name)
          {
            id: network.id, host_id: network.host_id, host: host_name, name: network.name, cidr: network.cidr, created_at: network.created_at,
            members: row.members.map { |item| {vm_id: item.member.vm_id, vm: item.vm_name, address: item.member.address, mac: item.member.mac} },
          }
        end

        def join_all(network : Hotdish::PrivateNetworks::Network, refs : Array(String), who : Hotdish::Audit::Actor) : {Array({String, Int64}), Array({String, String})}
          jobs = [] of {String, Int64}
          errors = [] of {String, String}
          refs.each do |ref|
            vm = resolve_vm(ref)
            unless vm
              errors << {ref, "no VM named #{ref}"}
              next
            end
            begin
              jobs << {vm.name, Hotdish::PrivateNetworks::Service.join(network, vm, who)}
            rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
              errors << {vm.name, error.message || "that failed"}
            end
          end
          {jobs, errors}
        end

        def not_found : String
          Pages.not_found(context, "network", "Private network not found", "There's no private network with that ID.", PATH, "Back to private networks")
        end

        def index(name : String = "", host_id : Int64? = nil, error : String? = nil) : String
          title = "Private networks"
          nav = "private_networks"
          rows = Presenters::PrivateNetworkListing.groups.flat_map { |group| group.networks.map { |row| {group.host, row} } }
          open_form = !error.nil? || rows.empty?
          hosts = Presenters::PrivateNetworkListing.hosts
          selected_host = host_id || hosts.first?.try(&.id)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "private_networks/index.ecr"
        end

        def show : String
          network = find()
          return not_found() unless network
          title = network.name
          nav = "private_networks"
          row = Presenters::PrivateNetworkListing.row_for(network)
          host_name = Presenters::PrivateNetworkListing.hosts.find { |host| host.id == network.host_id }.try(&.name) || "unknown"
          candidates = Presenters::PrivateNetworkListing.candidates(network)
          all_candidates_running = candidates.all?(&.running)
          host_vm_count = Hotdish::VMs::Repo.for_host(network.host_id).size
          recent_jobs = Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::PRIVATE_NETWORK, network.id, 20)
          subject_paths = Presenters::JobSubjects.paths_for(recent_jobs)
          recent_places = Hotdish::Jobs::Slots.places(recent_jobs.select(&.waiting?).map(&.id))
          recent_rows = Presenters::JobRow.build_all(recent_jobs, subject_paths, recent_places)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "private_networks/show.ecr"
        end

        def create : String
          name = text("name") || ""
          host_id = number("host_id")
          begin
            network = Hotdish::PrivateNetworks::Service.create(host_id || raise(Hotdish::PrivateNetworks::ValidationError.new("pick a host")), name, actor(context))
            redirect_with(context, "#{PATH}/#{network.id}", "success", "Created #{network.name}. Now pick the VMs that go on it.")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a private network: #{error.message}" }
            response.status_code = Api.status_for(error) == 502 ? 502 : 422
            index(name, host_id, sentence(error.message))
          end
        end

        def add_members : String
          network = find()
          return not_found() unless network
          path = "#{PATH}/#{network.id}"
          refs = vm_refs()
          return redirect_with(context, path, "error", "Tick at least one VM to add.") if refs.empty?
          jobs, errors = join_all(network, refs, actor(context))
          unless errors.empty?
            sentences = Presenters::VMPresenter.sentences(errors.map(&.[1]))
            flash(context, "error", errors.map { |(name, message)| "#{name}: #{sentences[message]}" }.join(" "))
          end
          unless jobs.empty?
            listing = jobs.map { |(name, job_id)| "#{name} (job #{job_id})" }.join(", ")
            flash(context, "success", "Adding #{listing} to #{network.name}. Each private address shows up in a few seconds.")
          end
          Web.redirect(context, path)
          ""
        end

        def remove_member : String
          network = find()
          return not_found() unless network
          path = "#{PATH}/#{network.id}"
          begin
            vm = find_vm!()
            job_id = Hotdish::PrivateNetworks::Service.leave(network, vm, actor(context))
            redirect_with(context, path, "success", "Taking #{vm.name} off #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(context, path, "error", sentence(error.message))
          end
        end

        def delete : String
          network = find()
          return not_found() unless network
          unless text("confirm_name") == network.name
            return redirect_with(context, "#{PATH}/#{network.id}", "error", "That name didn't match, so #{network.name} wasn't deleted.")
          end
          begin
            job_id = Hotdish::PrivateNetworks::Service.delete(network, actor(context))
            redirect_with(context, PATH, "success", "Deleting #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(context, "#{PATH}/#{network.id}", "error", sentence(error.message))
          end
        end
      end
    end
  end
end
