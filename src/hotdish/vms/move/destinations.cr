module Hotdish
  module VMs
    module Move
      class Destinations
        def destinations(vm : VM) : Array(Destination)
          rows = Hotdish.db.reader.query_all("SELECT id, name FROM hosts WHERE id != ? ORDER BY name", vm.host_id) { |rs| {rs.read(Int64), rs.read(String)} }
          return [] of Destination if rows.empty?
          arch = arch_of(vm.host_id)
          results = Channel({Int32, Destination}).new(rows.size)
          rows.each_with_index do |(id, name), index|
            spawn(name: "move-destination-#{id}") do
              reason = begin
                target_problem(vm, id, name, arch)
              rescue error
                error.message || "couldn't check #{name}"
              end
              results.send({index, Destination.new(id, name, reason.nil?, reason, IpPool.free_count(id))})
            end
          end
          collected = Array(Destination?).new(rows.size, nil)
          rows.size.times do
            index, destination = results.receive
            collected[index] = destination
          end
          collected.compact
        end

        def target_problem(vm : VM, host_id : Int64, name : String, arch : String?) : String?
          host = Hosts.get?(host_id)
          return "#{name} isn't connected to the panel" unless host
          return "#{name} is offline" unless online?(host)
          return Intake.message(name).rchop('.') unless Intake.accepts?(host_id)
          if arch && host.arch != arch
            return "#{name} runs #{host.arch} and #{vm.name} needs #{arch}, so it can't run there"
          end
          held = IpPool.addresses_for(vm.id)
          needs_ipv4 = held.empty? || held.any? { |entry| !entry.ipv6? }
          free = needs_ipv4 ? IpPool.free_count(host_id) : 0
          return "#{name} has no free addresses in its IP pool. Add some on the Network page first" if needs_ipv4 && free == 0
          wanted4 = held.count { |entry| !entry.ipv6? }
          if wanted4 > free
            return "#{name} has #{free} free #{free == 1 ? "address" : "addresses"} in its IP pool and #{vm.name} needs #{wanted4}. Add more on the Network page first, or remove some of #{vm.name}'s extra addresses"
          end
          begin
            host.move_info
          rescue error : Host::Error
            return error.message || "#{name} can't take VMs yet"
          end
          if held.any?(&.ipv6?)
            return "#{host.ipv6_update_message}. #{vm.name} has an IPv6 address" unless host.ipv6?
            unless IpPool.ipv6_room?(host_id)
              return "#{name} has no IPv6 block with a free address. Add one on its Network tab first, or remove #{vm.name}'s IPv6 address"
            end
          end
          extra_gb = Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", vm.id, as: Int64)
          if extra_gb > 0 && !supports_disks?(host)
            return "#{disks_update_message(name)}. #{vm.name} has extra disks"
          end
          reasons = begin
            Capacity.check(host, vm.vcpus, vm.ram_mb, vm.disk_gb + extra_gb)
          rescue error : Host::Error
            return "couldn't read how much room #{name} has: #{error.message}"
          end
          return "#{name} doesn't have room: #{reasons.first}" unless reasons.empty?
          begin
            return "#{name} already has a VM named #{vm.name} that Hot Dish doesn't manage" if host.domain(vm.name)
          rescue error : Host::Error
            return "couldn't check #{name}: #{error.message}"
          end
          nil
        end

        def supports_disks?(host : Host) : Bool
          host.supports?(HostTypes::MOVE_DISKS_FEATURE)
        rescue Host::Error
          false
        end

        def disks_update_message(host_name : String) : String
          "Update #{host_name} first, its agent is too old to move a VM with extra disks or snapshots"
        end

        def host_name(host_id : Int64) : String?
          Hosts::Repo.name?(host_id)
        end

        def arch_of(host_id : Int64) : String?
          Hosts.get?(host_id).try(&.arch) || Hotdish.db.reader.query_one?("SELECT arch FROM hosts WHERE id = ?", host_id, as: String?).try(&.presence)
        end

        def online?(host : Host) : Bool
          host.online?
        rescue Host::Error
          false
        end
      end
    end
  end
end
