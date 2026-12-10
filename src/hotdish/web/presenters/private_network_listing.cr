require "../../private_networks"

module Hotdish
  module Web
    module Presenters
      module PrivateNetworkListing
        record HostChoice, id : Int64, name : String
        record MemberRow, member : Hotdish::PrivateNetworks::Member, vm_name : String
        record NetworkRow, network : Hotdish::PrivateNetworks::Network, members : Array(MemberRow)
        record HostGroup, host : HostChoice, networks : Array(NetworkRow)
        record Candidate, vm : Hotdish::VMs::VM, running : Bool

        def self.hosts : Array(HostChoice)
          Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY id") { |rs| HostChoice.new(rs.read(Int64), rs.read(String)) }
        end

        def self.row_for(network : Hotdish::PrivateNetworks::Network, names : Hash(Int64, String) = Hotdish::VMs::Repo.for_host(network.host_id).to_h { |vm| {vm.id, vm.name} }) : NetworkRow
          members = Hotdish::PrivateNetworks::Repo.members(network.id).map { |member| MemberRow.new(member, names[member.vm_id]? || "unknown") }
          NetworkRow.new(network, members.sort_by(&.vm_name))
        end

        def self.groups : Array(HostGroup)
          hosts.compact_map do |host|
            names = Hotdish::VMs::Repo.for_host(host.id).to_h { |vm| {vm.id, vm.name} }
            networks = Hotdish::PrivateNetworks::Repo.for_host(host.id).map { |network| row_for(network, names) }
            networks.empty? ? nil : HostGroup.new(host, networks)
          end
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
      end
    end
  end
end
