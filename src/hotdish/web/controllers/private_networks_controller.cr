require "../controller"
require "json"
require "uri"
require "../helpers"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/job_text"
require "../presenters/job_subjects"
require "../../private_networks"

module Hotdish
  module Web
    module Controllers
      class PrivateNetworksController < Controller
        Log = ::Log.for("web.private_networks")

        PATH = "/network/private"

        record HostChoice, id : Int64, name : String
        record MemberRow, member : Hotdish::PrivateNetworks::Member, vm_name : String
        record NetworkRow, network : Hotdish::PrivateNetworks::Network, members : Array(MemberRow)
        record HostGroup, host : HostChoice, networks : Array(NetworkRow)
        record Candidate, vm : Hotdish::VMs::VM, running : Bool

        def self.routes : Nil
          get "/network/private" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/network/private" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/network/private/:id" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/network/private/:id/members" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).add_members
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/network/private/:id/members/:vm/remove" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).remove_member
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/network/private/:id/delete" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/private-networks" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).vm_join
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/vms/:name/private-networks/:id/remove" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).vm_leave
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/vms/:name/private-networks" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_vm_memberships
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/private-networks" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_vm_join
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/vms/:name/private-networks/:id/remove" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_vm_leave
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/private-networks" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/private-networks" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_create
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/private-networks/:id" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/private-networks/:id/members" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_add_members
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/private-networks/:id/members/:vm/remove" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_remove_member
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/private-networks/:id/delete" do |env|
            Hotdish::Web::Controllers::PrivateNetworksController.new(env).api_delete
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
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
          Api.call(context) { {private_networks: groups.flat_map(&.networks).map { |row| network_json(row) }}.to_json }
        end

        def api_create : String
          Api.call(context) do
            host_id = number("host_id") || raise Hotdish::PrivateNetworks::ValidationError.new("host_id must be a number")
            network = Hotdish::PrivateNetworks::Service.create(host_id, text("name") || "", actor(context))
            response.status_code = 201
            {private_network: network_json(row_for(network))}.to_json
          end
        end

        def api_show : String
          Api.call(context) { {private_network: network_json(row_for(find!()))}.to_json }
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
          text = (message || "that failed").strip
          return text if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def text(key : String) : String?
          value = (context.params.json.transform_values { |value| JSON::Any.new(value) })[key]?
          raw = value.try(&.as_s?) || context.params.body[key]?
          raw.try(&.strip).presence
        end

        def number(key : String) : Int64?
          case value = (context.params.json.transform_values { |value| JSON::Any.new(value) })[key]?.try(&.raw)
          when Int64  then value
          when String then value.strip.to_i64?
          else             context.params.body[key]?.try(&.strip.to_i64?)
          end
        end

        def vm_refs : Array(String)
          refs = [] of String
          if value = (context.params.json.transform_values { |value| JSON::Any.new(value) })["vm_ids"]?.try(&.as_a?)
            value.each { |item| refs << item.to_s }
          end
          if value = (context.params.json.transform_values { |value| JSON::Any.new(value) })["vms"]?.try(&.as_a?)
            value.each { |item| refs << item.to_s }
          end
          refs.concat(context.params.body.fetch_all("vm_ids[]"))
          refs.concat(context.params.body.fetch_all("vm_ids"))
          refs.map(&.strip).reject(&.empty?).uniq!
        end

        def resolve_vm(ref : String) : Hotdish::VMs::VM?
          Hotdish::VMs::Repo.find_by_name?(ref) || ref.to_i64?.try { |id| Hotdish::VMs::Repo.find?(id) }
        end

        def find : Hotdish::PrivateNetworks::Network?
          context.params.url["id"]?.try(&.to_i64?).try { |id| Hotdish::PrivateNetworks::Repo.find?(id) }
        end

        def find! : Hotdish::PrivateNetworks::Network
          find() || raise Hotdish::PrivateNetworks::NotFoundError.new("no private network with that ID")
        end

        def find_vm! : Hotdish::VMs::VM
          ref = context.params.url["vm"]? || ""
          resolve_vm(URI.decode(ref)) || raise Hotdish::VMs::NotFoundError.new("no VM named #{ref}")
        end

        def find_vm_named! : Hotdish::VMs::VM
          name = context.params.url["name"]? || ""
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
          vm = Hotdish::VMs::Repo.find_by_name?(context.params.url["name"]? || "")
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
          vm = Hotdish::VMs::Repo.find_by_name?(context.params.url["name"]? || "")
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

        def hosts : Array(HostChoice)
          Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY id") { |rs| HostChoice.new(rs.read(Int64), rs.read(String)) }
        end

        def row_for(network : Hotdish::PrivateNetworks::Network) : NetworkRow
          names = Hotdish::VMs::Repo.for_host(network.host_id).to_h { |vm| {vm.id, vm.name} }
          members = Hotdish::PrivateNetworks::Repo.members(network.id).map { |member| MemberRow.new(member, names[member.vm_id]? || "unknown") }
          NetworkRow.new(network, members.sort_by(&.vm_name))
        end

        def groups : Array(HostGroup)
          hosts.compact_map do |host|
            networks = Hotdish::PrivateNetworks::Repo.for_host(host.id).map { |network| row_for(network) }
            networks.empty? ? nil : HostGroup.new(host, networks)
          end
        end

        def network_json(row : NetworkRow) : NamedTuple
          network = row.network
          host_name = hosts.find { |host| host.id == network.host_id }.try(&.name)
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

        def candidates(network : Hotdish::PrivateNetworks::Network) : Array(Candidate)
          member_ids = Hotdish::PrivateNetworks::Repo.members(network.id).map(&.vm_id).to_set
          running = begin
            Hotdish::Hosts.get?(network.host_id).try { |host| host.list_domains.select(&.state.up?).map(&.name).to_set }
          rescue Hotdish::Host::Error
            nil
          end
          Hotdish::VMs::Repo.for_host(network.host_id).reject { |vm| member_ids.includes?(vm.id) || !vm.ready? }.map do |vm|
            Candidate.new(vm, running.nil? || running.includes?(vm.name))
          end
        end

        def not_found : String
          Pages.not_found(context, "network", "Private network not found", "There's no private network with that ID.", PATH, "Back to private networks")
        end

        def index(name : String = "", host_id : Int64? = nil, error : String? = nil) : String
          title = "Private networks"
          nav = "private_networks"
          groups = self.groups
          hosts = self.hosts
          selected_host = host_id || hosts.first?.try(&.id)
          env = context
          render "src/views/private_networks/index.ecr", "src/views/layout.ecr"
        end

        def show : String
          network = find()
          return not_found() unless network
          title = network.name
          nav = "private_networks"
          row = row_for(network)
          host_name = hosts.find { |host| host.id == network.host_id }.try(&.name) || "unknown"
          candidates = self.candidates(network)
          host_vm_count = Hotdish::VMs::Repo.for_host(network.host_id).size
          recent_jobs = Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::PRIVATE_NETWORK, network.id, 20)
          subject_paths = JobSubjects.paths_for(recent_jobs)
          recent_places = Hotdish::Jobs::Slots.places(recent_jobs.select(&.waiting?).map(&.id))
          env = context
          render "src/views/private_networks/show.ecr", "src/views/layout.ecr"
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
          flash(context, "error", errors.map { |(name, message)| "#{name}: #{sentence(message)}" }.join(" ")) unless errors.empty?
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
