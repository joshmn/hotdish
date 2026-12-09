require "kemal"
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
    module Routes
      module PrivateNetworks
        extend Helpers

        Log = ::Log.for("web.private_networks")

        PATH = "/network/private"

        record HostChoice, id : Int64, name : String
        record MemberRow, member : Hotdish::PrivateNetworks::Member, vm_name : String
        record NetworkRow, network : Hotdish::PrivateNetworks::Network, members : Array(MemberRow)
        record HostGroup, host : HostChoice, networks : Array(NetworkRow)
        record Candidate, vm : Hotdish::VMs::VM, running : Bool

        def self.draw : Nil
          get PATH do |env|
            index(env)
          end

          post PATH do |env|
            create(env)
          end

          get "#{PATH}/:id" do |env|
            show(env)
          end

          post "#{PATH}/:id/members" do |env|
            add_members(env)
          end

          post "#{PATH}/:id/members/:vm/remove" do |env|
            remove_member(env)
          end

          post "#{PATH}/:id/delete" do |env|
            delete(env)
          end

          post "/vms/:name/private-networks" do |env|
            vm_join(env)
          end

          post "/vms/:name/private-networks/:id/remove" do |env|
            vm_leave(env)
          end

          get "/api/v1/vms/:name/private-networks" do |env|
            Api.call(env) do
              vm = find_vm_named!(env)
              {private_networks: memberships_json(vm)}.to_json
            end
          end

          post "/api/v1/vms/:name/private-networks" do |env|
            Api.call(env) do
              vm = find_vm_named!(env)
              network_id = number(env, "network_id") || raise Hotdish::PrivateNetworks::ValidationError.new("network_id must be a number")
              network = Hotdish::PrivateNetworks::Repo.find!(network_id)
              env.response.status_code = 202
              {job_id: Hotdish::PrivateNetworks::Service.join(network, vm, actor(env))}.to_json
            end
          end

          post "/api/v1/vms/:name/private-networks/:id/remove" do |env|
            Api.call(env) do
              vm = find_vm_named!(env)
              env.response.status_code = 202
              {job_id: Hotdish::PrivateNetworks::Service.leave(find!(env), vm, actor(env))}.to_json
            end
          end

          get "/api/v1/private-networks" do |env|
            Api.call(env) { {private_networks: groups.flat_map(&.networks).map { |row| network_json(row) }}.to_json }
          end

          post "/api/v1/private-networks" do |env|
            Api.call(env) do
              host_id = number(env, "host_id") || raise Hotdish::PrivateNetworks::ValidationError.new("host_id must be a number")
              network = Hotdish::PrivateNetworks::Service.create(host_id, text(env, "name") || "", actor(env))
              env.response.status_code = 201
              {private_network: network_json(row_for(network))}.to_json
            end
          end

          get "/api/v1/private-networks/:id" do |env|
            Api.call(env) { {private_network: network_json(row_for(find!(env)))}.to_json }
          end

          post "/api/v1/private-networks/:id/members" do |env|
            Api.call(env) do
              network = find!(env)
              jobs, errors = join_all(network, vm_refs(env), actor(env))
              raise Hotdish::PrivateNetworks::ValidationError.new("pick at least one VM") if jobs.empty? && errors.empty?
              raise Hotdish::PrivateNetworks::RefusedError.new(errors.first[1]) if jobs.empty?
              env.response.status_code = 202
              {jobs: jobs.map { |(name, job_id)| {vm: name, job_id: job_id} }, errors: errors.map { |(name, message)| {vm: name, error: message} }}.to_json
            end
          end

          post "/api/v1/private-networks/:id/members/:vm/remove" do |env|
            Api.call(env) do
              network = find!(env)
              vm = find_vm!(env)
              {job_id: Hotdish::PrivateNetworks::Service.leave(network, vm, actor(env))}.to_json
            end
          end

          post "/api/v1/private-networks/:id/delete" do |env|
            Api.call(env) do
              network = find!(env)
              raise Hotdish::PrivateNetworks::ValidationError.new("type the network's name to confirm") unless text(env, "confirm_name") == network.name
              {job_id: Hotdish::PrivateNetworks::Service.delete(network, actor(env))}.to_json
            end
          end
        end

        def self.sentence(message : String?) : String
          text = (message || "that failed").strip
          return text if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.text(env : HTTP::Server::Context, key : String) : String?
          value = env.params.json[key]?
          raw = value.is_a?(String) ? value : env.params.body[key]?
          raw.try(&.strip).presence
        end

        def self.number(env : HTTP::Server::Context, key : String) : Int64?
          value = env.params.json[key]?
          case value
          when Int64  then value
          when String then value.strip.to_i64?
          else             env.params.body[key]?.try(&.strip.to_i64?)
          end
        end

        def self.vm_refs(env : HTTP::Server::Context) : Array(String)
          refs = [] of String
          case value = env.params.json["vm_ids"]?
          when Array
            value.each { |item| refs << item.to_s }
          end
          case value = env.params.json["vms"]?
          when Array
            value.each { |item| refs << item.to_s }
          end
          refs.concat(env.params.body.fetch_all("vm_ids[]"))
          refs.concat(env.params.body.fetch_all("vm_ids"))
          refs.map(&.strip).reject(&.empty?).uniq
        end

        def self.resolve_vm(ref : String) : Hotdish::VMs::VM?
          Hotdish::VMs::Repo.find_by_name?(ref) || ref.to_i64?.try { |id| Hotdish::VMs::Repo.find?(id) }
        end

        def self.find(env : HTTP::Server::Context) : Hotdish::PrivateNetworks::Network?
          env.params.url["id"]?.try(&.to_i64?).try { |id| Hotdish::PrivateNetworks::Repo.find?(id) }
        end

        def self.find!(env : HTTP::Server::Context) : Hotdish::PrivateNetworks::Network
          find(env) || raise Hotdish::PrivateNetworks::NotFoundError.new("no private network with that ID")
        end

        def self.find_vm!(env : HTTP::Server::Context) : Hotdish::VMs::VM
          ref = env.params.url["vm"]? || ""
          resolve_vm(URI.decode(ref)) || raise Hotdish::VMs::NotFoundError.new("no VM named #{ref}")
        end

        def self.find_vm_named!(env : HTTP::Server::Context) : Hotdish::VMs::VM
          name = env.params.url["name"]? || ""
          Hotdish::VMs::Repo.find_by_name?(name) || raise Hotdish::VMs::NotFoundError.new("no VM named #{name}")
        end

        def self.memberships_json(vm : Hotdish::VMs::VM) : Array(NamedTuple(id: Int64, name: String, cidr: String, address: String, mac: String, interface: String))
          Hotdish::PrivateNetworks::Repo.memberships(vm.id).compact_map do |member|
            Hotdish::PrivateNetworks::Repo.find?(member.network_id).try do |network|
              {id: network.id, name: network.name, cidr: network.cidr, address: member.address, mac: member.mac, interface: network.interface}
            end
          end
        end

        def self.vm_path(vm : Hotdish::VMs::VM) : String
          "/vms/#{URI.encode_path_segment(vm.name)}/network"
        end

        def self.vm_join(env : HTTP::Server::Context) : String
          vm = Hotdish::VMs::Repo.find_by_name?(env.params.url["name"]? || "")
          return redirect_with(env, "/vms", "error", "No VM with that name.") unless vm
          network = number(env, "network_id").try { |id| Hotdish::PrivateNetworks::Repo.find?(id) }
          return redirect_with(env, vm_path(vm), "error", "Pick a private network to join.") unless network
          begin
            job_id = Hotdish::PrivateNetworks::Service.join(network, vm, actor(env))
            redirect_with(env, vm_path(vm), "success", "Adding #{vm.name} to #{network.name} (job #{job_id}). Its private address shows up in a few seconds.")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(env, vm_path(vm), "error", sentence(error.message))
          end
        end

        def self.vm_leave(env : HTTP::Server::Context) : String
          vm = Hotdish::VMs::Repo.find_by_name?(env.params.url["name"]? || "")
          return redirect_with(env, "/vms", "error", "No VM with that name.") unless vm
          network = find(env)
          return redirect_with(env, vm_path(vm), "error", "There's no private network with that ID.") unless network
          begin
            job_id = Hotdish::PrivateNetworks::Service.leave(network, vm, actor(env))
            redirect_with(env, vm_path(vm), "success", "Taking #{vm.name} off #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(env, vm_path(vm), "error", sentence(error.message))
          end
        end

        def self.hosts : Array(HostChoice)
          Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY id") { |rs| HostChoice.new(rs.read(Int64), rs.read(String)) }
        end

        def self.row_for(network : Hotdish::PrivateNetworks::Network) : NetworkRow
          names = Hotdish::VMs::Repo.for_host(network.host_id).to_h { |vm| {vm.id, vm.name} }
          members = Hotdish::PrivateNetworks::Repo.members(network.id).map { |member| MemberRow.new(member, names[member.vm_id]? || "unknown") }
          NetworkRow.new(network, members.sort_by(&.vm_name))
        end

        def self.groups : Array(HostGroup)
          hosts.compact_map do |host|
            networks = Hotdish::PrivateNetworks::Repo.for_host(host.id).map { |network| row_for(network) }
            networks.empty? ? nil : HostGroup.new(host, networks)
          end
        end

        def self.network_json(row : NetworkRow) : NamedTuple
          network = row.network
          host_name = hosts.find { |host| host.id == network.host_id }.try(&.name)
          {
            id: network.id, host_id: network.host_id, host: host_name, name: network.name, cidr: network.cidr, created_at: network.created_at,
            members: row.members.map { |item| {vm_id: item.member.vm_id, vm: item.vm_name, address: item.member.address, mac: item.member.mac} },
          }
        end

        def self.join_all(network : Hotdish::PrivateNetworks::Network, refs : Array(String), who : Hotdish::Audit::Actor) : {Array({String, Int64}), Array({String, String})}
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

        def self.candidates(network : Hotdish::PrivateNetworks::Network) : Array(Candidate)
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

        def self.not_found(env : HTTP::Server::Context) : String
          Pages.not_found(env, "network", "Private network not found", "There's no private network with that ID.", PATH, "Back to private networks")
        end

        def self.index(env : HTTP::Server::Context, name : String = "", host_id : Int64? = nil, error : String? = nil) : String
          title = "Private networks"
          nav = "private_networks"
          groups = self.groups
          hosts = self.hosts
          selected_host = host_id || hosts.first?.try(&.id)
          render "src/views/private_networks/index.ecr", "src/views/layout.ecr"
        end

        def self.show(env : HTTP::Server::Context) : String
          network = find(env)
          return not_found(env) unless network
          title = network.name
          nav = "private_networks"
          row = row_for(network)
          host_name = hosts.find { |host| host.id == network.host_id }.try(&.name) || "unknown"
          candidates = self.candidates(network)
          host_vm_count = Hotdish::VMs::Repo.for_host(network.host_id).size
          recent_jobs = Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::PRIVATE_NETWORK, network.id, 20)
          subject_paths = JobSubjects.paths_for(recent_jobs)
          recent_places = Hotdish::Jobs::Slots.places(recent_jobs.select(&.waiting?).map(&.id))
          render "src/views/private_networks/show.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          name = text(env, "name") || ""
          host_id = number(env, "host_id")
          begin
            network = Hotdish::PrivateNetworks::Service.create(host_id || raise(Hotdish::PrivateNetworks::ValidationError.new("pick a host")), name, actor(env))
            redirect_with(env, "#{PATH}/#{network.id}", "success", "Created #{network.name}. Now pick the VMs that go on it.")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a private network: #{error.message}" }
            env.response.status_code = Api.status_for(error) == 502 ? 502 : 422
            index(env, name, host_id, sentence(error.message))
          end
        end

        def self.add_members(env : HTTP::Server::Context) : String
          network = find(env)
          return not_found(env) unless network
          path = "#{PATH}/#{network.id}"
          refs = vm_refs(env)
          return redirect_with(env, path, "error", "Tick at least one VM to add.") if refs.empty?
          jobs, errors = join_all(network, refs, actor(env))
          flash(env, "error", errors.map { |(name, message)| "#{name}: #{sentence(message)}" }.join(" ")) unless errors.empty?
          unless jobs.empty?
            listing = jobs.map { |(name, job_id)| "#{name} (job #{job_id})" }.join(", ")
            flash(env, "success", "Adding #{listing} to #{network.name}. Each private address shows up in a few seconds.")
          end
          env.redirect(path)
          ""
        end

        def self.remove_member(env : HTTP::Server::Context) : String
          network = find(env)
          return not_found(env) unless network
          path = "#{PATH}/#{network.id}"
          begin
            vm = find_vm!(env)
            job_id = Hotdish::PrivateNetworks::Service.leave(network, vm, actor(env))
            redirect_with(env, path, "success", "Taking #{vm.name} off #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(env, path, "error", sentence(error.message))
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          network = find(env)
          return not_found(env) unless network
          unless text(env, "confirm_name") == network.name
            return redirect_with(env, "#{PATH}/#{network.id}", "error", "That name didn't match, so #{network.name} wasn't deleted.")
          end
          begin
            job_id = Hotdish::PrivateNetworks::Service.delete(network, actor(env))
            redirect_with(env, PATH, "success", "Deleting #{network.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(env, "#{PATH}/#{network.id}", "error", sentence(error.message))
          end
        end
      end
    end
  end
end
