require "./guest_network"
require "json"
require "./service"
require "./moving"
require "./reservations"
require "./netplan"
require "./guest_os"
require "./vlans"
require "./networking"
require "../remote/pki"
require "../backups/chain_reset"

module Hotdish
  module VMs
    module Move
      Log = ::Log.for("move")

      ASSUMED_RATE   = 12_500_000_i64
      SHUTDOWN_GUESS =         30_i64
      PREPARE_GUESS  =         60_i64
      BOOT_GUESS     =         45_i64
      SPARE_BYTES    = 1024_i64 * 1024 * 1024
      GIB            = 1024_i64 * 1024 * 1024
      TAILSCALE      = IPv4::Cidr.parse("100.64.0.0/10")

      class_property issue_keys : Proc(Credentials) = -> { Credentials.issue }
      class_property hosts_changed : Proc(Int64, Nil) = ->(_host_id : Int64) { }
      class_property boot_timeout : Time::Span = 5.minutes
      class_property address_timeout : Time::Span = 2.minutes
      class_property poll_interval : Time::Span = 2.seconds
      class_property connect_seconds : Int32 = 30
      class_property wait_seconds : Int32 = 90
      class_property probe_seconds : Int32 = 3
      class_property receive_grace : Time::Span = 15.minutes

      record Credentials, ca : String, server_cert : String, server_key : String, client_cert : String, client_key : String do
        def self.issue : Credentials
          server = Remote::PKI.issue_pair("hotdish move receiver", true)
          client = Remote::PKI.issue_pair("hotdish move sender", false)
          new(Remote::PKI.ca_pem, server[0], server[1], client[0], client[1])
        end

        def receiver_keys : HostTypes::MoveKeys
          HostTypes::MoveKeys.new(ca, server_cert, server_key, Remote::PKI.fingerprint(client_cert))
        end

        def sender_keys : HostTypes::MoveKeys
          HostTypes::MoveKeys.new(ca, client_cert, client_key, Remote::PKI.fingerprint(server_cert))
        end
      end

      record Destination, id : Int64, name : String, usable : Bool, reason : String?, free_addresses : Int32 do
        include JSON::Serializable
      end

      record PlanDisk, name : String, target : String, files : Int32, bytes : Int64, virtual_bytes : Int64 do
        include JSON::Serializable
      end

      record Plan,
        vm_id : Int64,
        vm_name : String,
        source_id : Int64,
        source_name : String,
        target_id : Int64,
        target_name : String,
        address : String?,
        vlan : Int32?,
        new_mac : String?,
        old_address : String?,
        tailscale_ip : String?,
        links : Array(String),
        via : String?,
        rate : Int64,
        measured : Bool,
        disk_bytes : Int64,
        virtual_bytes : Int64,
        downtime_seconds : Int64,
        downtime_high_seconds : Int64,
        running : Bool,
        protected : Bool,
        private_networks : Array(String),
        firewalls : Array(String),
        problems : Array(String),
        ipv6_block : String? = nil,
        old_ipv6 : String? = nil,
        ipv6_only : Bool = false,
        disks : Array(PlanDisk) = [] of PlanDisk,
        snapshots : Array(String) = [] of String,
        manual_network : Bool = false,
        new_prefix : Int32? = nil,
        new_gateway : String? = nil,
        new_dns : Array(String) = [] of String,
        old_extras : Array(String) = [] of String do
        include JSON::Serializable

        def ready? : Bool
          problems.empty?
        end
      end

      def self.port : Int32
        value = Settings.int("vm.move_port")
        (1..65535).includes?(value) ? value : 8042
      end

      def self.destinations(vm : VM) : Array(Destination)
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

      def self.target_problem(vm : VM, host_id : Int64, name : String, arch : String?) : String?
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

      def self.check(vm : VM, host_id : Int64, address : String? = nil, probe : Bool = true) : Plan
        current = Repo.find!(vm.id)
        problems = [] of String
        source = Hosts.get?(current.host_id)
        source_name = host_name(current.host_id)
        target_name = host_name(host_id) || raise NotFoundError.new("there's no host with id #{host_id}")
        raise ValidationError.new("#{current.name} is already on #{target_name}") if host_id == current.host_id
        problems << status_problem(current) unless current.ready?
        problems << GuestNetwork.refusal(current.name, "give it an address on another host") unless GuestNetwork.managed?(current.id)
        problems << "#{current.name} is already moving" if Moving.active?(current.id)
        if Hotdish.db.reader.query_one?("SELECT iso_name FROM vm_iso_installs WHERE vm_id = ? AND ejected_at IS NULL", current.id, as: String)
          problems << "#{current.name} still has an ISO in its CD drive. Eject it first, since the ISO stays on this host"
        end
        if pending = IpPool.reserved_for(current.id)
          problems << Reservations.refusal(current.name, pending.address)
        end
        held = IpPool.addresses_for(current.id)
        old_ipv6 = held.find(&.ipv6?)
        ipv6_only = !old_ipv6.nil? && held.none? { |entry| !entry.ipv6? }
        parts = Networking.split(held)
        old_extras = parts.try(&.[2]) || [] of IpPool::Address
        data_disks = Hotdish.db.reader.query_all("SELECT name FROM vm_disks WHERE vm_id = ? ORDER BY name", current.id, as: String)
        primary = ipv6_only ? nil : IpPool.lead_for(current.id, 4)
        arch = arch_of(current.host_id)
        if problem = target_problem(current, host_id, target_name, arch)
          problems << problem
        end

        source_info = nil
        disk = nil
        running = false
        snapshot_names = [] of String
        stale_source = false
        if source.nil? || !online?(source)
          problems << "#{source_name || "The host #{current.name} is on"} is offline"
        else
          begin
            source_info = source.move_info
            snapshot_names = source.list_snapshots(current.name).map(&.name)
            if !data_disks.empty? || !snapshot_names.empty?
              unless supports_disks?(source)
                stale_source = true
                problems << "#{disks_update_message(source.name)}. #{current.name} has #{layers_words(data_disks, snapshot_names)}"
              end
            end
            disk = source.move_source(current.name)
            running = source.domain(current.name).try { |info| !info.state.shut_off? } || false
          rescue error : Host::Error
            problems << (error.message || "couldn't check #{source.name}")
          end
        end
        if !data_disks.empty? || !snapshot_names.empty?
          if (target_host = Hosts.get?(host_id)) && online?(target_host) && !supports_disks?(target_host)
            problems << "#{disks_update_message(target_name)}. #{current.name} has #{layers_words(data_disks, snapshot_names)}"
          end
        end
        disk.try { |found| problems.concat(source_problems(current.name, found, data_disks)) } unless stale_source

        picked = ipv6_only ? nil : peek_address(host_id, address, problems, target_name)
        if picked
          extra4 = held.count { |entry| !entry.ipv6? } - 1
          if extra4 > 0
            mac = (picked.provider_mac || current.mac).downcase
            room = IpPool.free_extra_count(host_id, IpPool::VlanMatch.only(picked.vlan), mac)
            room -= 1 if picked.free? && (picked.provider_mac.nil? || picked.provider_mac.try(&.downcase) == mac)
            if room < extra4
              where = picked.vlan.try { |tag| " on VLAN #{tag}, which #{picked.address} is on" } || ""
              problems << "#{target_name} has #{room} free #{room == 1 ? "address" : "addresses"}#{where} for #{current.name}'s #{extra4} extra #{extra4 == 1 ? "address" : "addresses"}. Add more on its Network tab first, or remove some of #{current.name}'s extra addresses"
            end
          end
        end
        block = nil
        if old_ipv6 && (ipv6_only || picked)
          same_vlan = ipv6_only ? IpPool::VlanMatch.any : IpPool::VlanMatch.only(picked.try(&.vlan))
          block = IpPool.ipv6_room?(host_id, same_vlan)
          if block.nil?
            where = picked.try(&.vlan).try { |tag| " on VLAN #{tag}, which #{picked.try(&.address)} is on" } || ""
            problems << "#{target_name} has no IPv6 block with a free address#{where}. Add one on its Network tab first, or remove #{current.name}'s IPv6 address"
          elsif ipv6_only && (wanted = address.presence)
            value = IPv6.parse?(wanted)
            problems << "#{wanted} isn't in #{target_name}'s IPv6 blocks" unless value && IpPool.ipv6_blocks(host_id).any? { |subnet| IPv6::Cidr.parse(subnet.cidr).contains?(value) }
          end
        end
        target = Hosts.get?(host_id)
        target_info = nil
        if target && online?(target)
          begin
            target_info = target.move_info
          rescue Host::Error
          end
        end
        if disk && target_info && target_info.disk_free_bytes > 0 && target_info.disk_free_bytes < disk.total_bytes + SPARE_BYTES
          problems << "#{target_name} has #{human_bytes(target_info.disk_free_bytes)} free for disks and #{current.name} needs #{human_bytes(disk.total_bytes + SPARE_BYTES)}"
        end

        links = links_for(host_id, source_info, target_info)
        rate = ASSUMED_RATE
        measured = false
        if probe && problems.empty? && source && target && !links.empty?
          begin
            transfer = probe_link(current.name, source, target, links)
            rate = {transfer.rate, 1_i64}.max
            measured = true
            links = [transfer.address] + links.reject { |link| link == transfer.address }
          rescue error : Host::Error | Error
            problems << "#{source.name} can't reach #{target_name} to copy the disk. #{reach_advice(source.name, target_name)} The error was: #{error.message}"
          end
        end
        problems << "Hot Dish doesn't know any address for #{target_name} that #{source_name} could use" if links.empty? && source_info && target_info

        via = links.first?.try { |link| tailscale?(link) || link == target_info.try(&.tailscale) ? "Tailscale" : "#{target_name}'s address #{link}" }
        extra_gb = Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", current.id, as: Int64)
        bytes = disk.try(&.total_bytes) || (current.disk_gb + extra_gb) * GIB
        manual = GuestOs.profile_for(current).nil?
        copy = bytes // {rate, 1_i64}.max
        low = SHUTDOWN_GUESS + copy + PREPARE_GUESS + BOOT_GUESS
        high = Service.shutdown_timeout.total_seconds.to_i64 + copy + PREPARE_GUESS * 2 + BOOT_GUESS * 2
        Plan.new(
          vm_id: current.id,
          vm_name: current.name,
          source_id: current.host_id,
          source_name: source_name || "host #{current.host_id}",
          target_id: host_id,
          target_name: target_name,
          address: picked.try(&.address),
          vlan: ipv6_only ? block.try(&.vlan) : picked.try(&.vlan),
          new_mac: picked.try(&.provider_mac).try { |mac| mac.downcase == current.mac.downcase ? nil : mac.downcase },
          old_address: primary.try(&.address),
          tailscale_ip: current.tailscale_ip,
          links: links,
          via: via,
          rate: rate,
          measured: measured,
          disk_bytes: bytes,
          virtual_bytes: disk.try { |found| found.all_files.select(&.top).sum(0_i64, &.virtual_bytes) } || (current.disk_gb + extra_gb) * GIB,
          downtime_seconds: low,
          downtime_high_seconds: high,
          running: running,
          protected: current.protected?,
          private_networks: private_network_names(current.id),
          firewalls: Firewalls::Repo.for_vm(current.id).map(&.name),
          problems: problems.uniq,
          ipv6_block: block.try(&.cidr),
          old_ipv6: old_ipv6.try(&.address),
          ipv6_only: ipv6_only,
          disks: disk.try { |found| plan_disks(current.name, found) } || [] of PlanDisk,
          snapshots: snapshot_names,
          manual_network: manual,
          new_prefix: manual ? picked.try(&.prefix) : nil,
          new_gateway: manual ? picked.try(&.gateway) : nil,
          new_dns: manual ? (picked.try(&.dns) || [] of String) : [] of String,
          old_extras: old_extras.map(&.address)
        )
      end

      def self.supports_disks?(host : Host) : Bool
        host.supports?(HostTypes::MOVE_DISKS_FEATURE)
      rescue Host::Error
        false
      end

      def self.disks_update_message(host_name : String) : String
        "Update #{host_name} first, its agent is too old to move a VM with extra disks or snapshots"
      end

      def self.layers_words(data_disks : Array(String), snapshots : Array(String)) : String
        parts = [] of String
        parts << "extra disks (#{data_disks.join(", ")})" unless data_disks.empty?
        parts << "#{snapshots.size} #{snapshots.size == 1 ? "snapshot" : "snapshots"}" unless snapshots.empty?
        parts.join(" and ")
      end

      def self.source_problems(name : String, disk : HostTypes::MoveSource, data_disks : Array(String)) : Array(String)
        problems = [] of String
        files = disk.all_files
        odd = files.reject { |file| file.format == "qcow2" }
        odd.each { |file| problems << "#{file.name == File.basename(disk.disk_path) ? "#{name}'s disk" : file.name} is #{file.format}, but only qcow2 disks can move" }
        files.group_by(&.drive).each_value do |chain|
          if backing = chain.first.backing
            problems << "#{name}'s disk depends on another file (#{backing}), so it can't be copied on its own"
          end
        end
        unless disk.files.empty?
          copied = disk.files.reject(&.backing).compact_map { |file| file.name.match(/\A#{Regex.escape(name)}_([a-z][a-z0-9]*)\.qcow2\z/).try(&.[1]) }.sort
          unless copied == data_disks.sort
            problems << "#{name}'s extra disks in Hot Dish (#{data_disks.join(", ").presence || "none"}) don't match the disks on its host (#{copied.join(", ").presence || "none"}). Check its Extra disks list first"
          end
        end
        problems
      end

      def self.plan_disks(name : String, disk : HostTypes::MoveSource) : Array(PlanDisk)
        disk.all_files.group_by(&.drive).map do |drive, chain|
          base = chain.first.name
          label = base.match(/\A#{Regex.escape(name)}_([a-z][a-z0-9]*)\.qcow2\z/).try(&.[1]) || "main"
          PlanDisk.new(label, drive, chain.size, chain.sum(0_i64, &.bytes), chain.last.virtual_bytes)
        end
      end

      def self.file_names(host : Host, name : String) : Array(String)?
        source = host.move_source(name)
        source.files.empty? ? nil : source.files.map(&.name)
      rescue Host::Error
        nil
      end

      def self.start(vm : VM, host_id : Int64, address : String?, force_off : Bool, typed_name : String, actor : Audit::Actor, network_by_hand : Bool = false) : Int64
        target_name = host_name(host_id) || "host #{host_id}"
        details = {"to" => target_name, "address" => address.presence || "next free", "force_off" => force_off.to_s}
        details["network_by_hand"] = "yes" if network_by_hand
        Service.guarded(vm, actor, "vm.move", details) do |current|
          raise ValidationError.new("type #{current.name} to confirm the move") unless typed_name.strip == current.name
          if force_off && current.protected?
            raise ProtectedError.new("#{current.name} is protected, so it can't be forced off. Move it without forcing it off, or turn protection off first")
          end
          plan, source, target, move_id, reserved, reserved6, extras = Capacity.lock.synchronize do
            checked = check(current, host_id, address.presence, probe: false)
            raise Error.new(checked.problems.join(". ")) unless checked.ready?
            if checked.manual_network && !network_by_hand
              raise ValidationError.new("Hot Dish can't write the new address into #{current.name}, so it can't be reached on #{checked.target_name} until you set the address from its Console. Confirm that to move it")
            end
            from = Service.host_for(current)
            to = Hosts.get?(host_id) || raise Error.new("#{target_name} isn't connected to the panel")
            id, main, main6, more = reserve(current, from, to, checked.ipv6_only ? address.presence : checked.address, checked.ipv6_only, !checked.old_ipv6.nil?)
            {checked, from, to, id, main, main6, more}
          end
          details["disks"] = plan.disks.size.to_s if plan.disks.size > 1
          details["snapshots"] = plan.snapshots.size.to_s unless plan.snapshots.empty?
          begin
            params = {"from" => source.name, "to" => target.name, "address" => reserved.address, "address_id" => reserved.id.to_s, "links" => plan.links.join(","), "force_off" => force_off.to_s}
            params["old_addresses"] = IpPool.addresses_for(current.id).select { |entry| entry.state == "used" }.map(&.address).join(",")
            reserved6.try { |extra| params["ipv6"] = extra.address; params["ipv6_id"] = extra.id.to_s }
            unless extras.empty?
              params["extra"] = extras.map(&.address).join(",")
              params["extra_ids"] = extras.map(&.id).join(",")
            end
            job_id = Service.enqueue_claimed("vm.move", source, current.id, current.name, actor, params, [source.id, target.id]) do |reporter|
              Runner.new(move_id, current, source, target, reserved, plan.links, force_off, actor, reporter, reserved6, extras).run
            end
          rescue error
            Hotdish.db.transaction do |conn|
              conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", reserved.id, current.id)
              IpPool.release_ipv6_reserved_on(conn, target.id, current.id)
              IpPool.release_reserved_on(conn, target.id, current.id)
              conn.exec(IpPool::DROP_FREE_V6_SQL)
              conn.exec("DELETE FROM vm_moves WHERE id = ?", move_id)
            end
            raise error
          end
          Moving.attach_job(move_id, job_id)
          Repo.publish_state(current.id)
          job_id
        end
      end

      def self.install_waiting : Nil
        Jobs::Slots.register("vm.move") do |job|
          params = Hash(String, String).from_json(job.params)
          vm_id = job.vm_id || raise Error.new("job #{job.id} has no VM")
          address_id = params["address_id"]?.try(&.to_i64?) || raise Error.new("job #{job.id} has no address")
          ipv6_id = params["ipv6_id"]?.try(&.to_i64?)
          extra_ids = params["extra_ids"]?.to_s.split(",").compact_map(&.to_i64?)
          links = params["links"]?.to_s.split(",").reject(&.empty?)
          force_off = params["force_off"]? == "true"
          actor = job.audit_actor
          vm = Repo.find?(vm_id) || raise Error.new("the VM was deleted before its move started")
          Locks.claim(vm.host_id, vm.name)
          ->(reporter : Jobs::DatabaseReporter) do
            begin
              resume_waiting(job, vm_id, address_id, ipv6_id, links, force_off, actor, reporter, extra_ids)
            ensure
              Locks.release(vm.host_id, vm.name)
            end
          end
        end
      end

      def self.resume_waiting(job : Jobs::Job, vm_id : Int64, address_id : Int64, ipv6_id : Int64?, links : Array(String), force_off : Bool, actor : Audit::Actor, reporter : Jobs::DatabaseReporter, extra_ids : Array(Int64) = [] of Int64) : Nil
        vm = Repo.find?(vm_id) || raise Error.new("the VM was deleted before its move started")
        move = Moving.for_job(job.id)
        source = Hosts.get?(vm.host_id)
        target = move.try { |row| Hosts.get?(row.target_host_id) }
        address = IpPool.find_by_id?(address_id)
        extras = extra_ids.compact_map { |id| IpPool.find_by_id?(id) }.select { |entry| entry.vm_id == vm_id }
        unless move && move.state == "running" && source && target && address && extras.size == extra_ids.size
          settle_interrupted(vm, job, reporter)
          raise Error.new("couldn't pick the move back up after the panel restarted. Start it again")
        end
        Runner.new(move.id, vm, source, target, address, links, force_off, actor, reporter, ipv6_id.try { |id| IpPool.find_by_id?(id) }, extras).run
      end

      def self.settle_interrupted(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Bool
        move = Moving.for_job(job.id) || Moving.active(vm.id)
        return false unless move && move.state.in?("running", "switched")
        current = Repo.find?(vm.id) || return false
        if move.switched? || current.host_id == move.target_host_id
          reporter.log("#{current.name} had already switched to #{host_name(move.target_host_id) || "its new host"} when the panel restarted")
          Finish.resume(current, move, job, reporter)
          return true
        end
        target = Hosts.get?(move.target_host_id)
        cleaned = false
        if target && online?(target)
          begin
            names = Hosts.get?(current.host_id).try { |source| online?(source) ? file_names(source, current.name) : nil }
            target.move_discard(move.vm_name, true, names)
            cleaned = true
            reporter.log("removed the half-made copy of #{move.vm_name} from #{target.name}")
          rescue error : Host::Error
            reporter.log("couldn't remove the half-made copy from #{target.name}: #{error.message}")
          end
        end
        Hotdish.db.transaction do |conn|
          move.address_id.try { |id| conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", id, current.id) }
          IpPool.release_ipv6_reserved_on(conn, move.target_host_id, current.id)
          IpPool.release_reserved_on(conn, move.target_host_id, current.id)
          conn.exec(IpPool::DROP_FREE_V6_SQL)
        end
        if move.was_running
          source = Hosts.get?(current.host_id)
          if move.started_on_target && !cleaned
            reporter.log("#{current.name} may still be running on #{target.try(&.name) || "the new host"}, so it was left off on its old host. Check the new host, then start #{current.name}")
          elsif source && online?(source)
            begin
              source.power(current.name, HostTypes::PowerAction::Start)
              reporter.log("started #{current.name} again on #{source.name}")
            rescue error : Host::Error
              reporter.log("couldn't start #{current.name} again: #{error.message}")
            end
          else
            reporter.log("#{current.name}'s old host is offline. Start #{current.name} once it's back")
          end
        end
        Moving.finish(move.id, "failed", "the panel restarted during the move")
        Repo.publish_state(current.id)
        Audit.record("vm.moved", Audit::Actor.system, current.name, {"error" => "the panel restarted during the move", "job_id" => job.id.to_s}, Audit::Result::Failed)
        false
      end

      def self.settle_leftovers(host_id : Int64? = nil) : Nil
        Moving.leftovers.each do |move|
          next if host_id && host_id != move.source_host_id && host_id != move.target_host_id
          next unless Hosts.get?(move.source_host_id) && Hosts.get?(move.target_host_id)
          job = move.job_id.try { |id| Jobs.find(id) } || next
          vm = Repo.find?(move.vm_id) || next
          settle_interrupted(vm, job, Jobs::DatabaseReporter.new(job.id))
        rescue error
          Log.error(exception: error) { "couldn't settle the unfinished move of #{move.vm_name}" }
        end
      end

      def self.leftover_message(name : String, source : String, reason : String?) : String
        "#{name} runs on its new host, but its old copy on #{source} couldn't be removed (#{reason}). The old copy is switched off. On #{source}, run: virsh undefine #{name} --nvram --snapshots-metadata, then delete #{name}.qcow2 and any files starting with #{name}.qcow2. or #{name}_ from /var/lib/hotdish/host/disks"
      end

      def self.reach_advice(source : String, target : String) : String
        "Put both hosts on Tailscale, or let #{source} reach #{target} on TCP port #{port}. If #{target}'s host firewall is on, add #{source}'s address and #{port} to Also allow these in #{target}'s hardening choices, like 203.0.113.4 #{port}."
      end

      def self.human_bytes(value : Int) : String
        units = ["B", "KB", "MB", "GB", "TB"]
        size = value.to_f
        unit = 0
        while size >= 1024 && unit < units.size - 1
          size /= 1024
          unit += 1
        end
        unit == 0 ? "#{value} B" : "#{size.round(size < 10 ? 1 : 0)} #{units[unit]}"
      end

      def self.rate_words(rate : Int64) : String
        megabits = rate * 8 / 1_000_000.0
        megabits >= 1000 ? "#{(megabits / 1000).round(1)} Gbit/s" : "#{megabits.round(megabits < 10 ? 1 : 0)} Mbit/s"
      end

      def self.minutes_words(seconds : Int64) : String
        return "under a minute" if seconds < 60
        minutes = (seconds / 60.0).ceil.to_i64
        return "about #{minutes} minute#{minutes == 1 ? "" : "s"}" if minutes < 120
        hours = (minutes / 60.0).round(1)
        "about #{hours} hours"
      end

      private def self.reserve(vm : VM, source : Host, target : Host, address : String?, ipv6_only : Bool, ipv6 : Bool) : {Int64, IpPool::Address, IpPool::Address?, Array(IpPool::Address)}
        Hotdish.db.transaction do |conn|
          if conn.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm.id, as: Int64) > 0
            raise BusyError.new("#{vm.name} is being backed up. Move it after the backup finishes")
          end
          if conn.query_one("SELECT COUNT(*) FROM vm_moves WHERE vm_id = ? AND state IN ('running', 'switched')", vm.id, as: Int64) > 0
            raise BusyError.new("#{vm.name} is already moving")
          end
          reserved = if ipv6_only
                       IpPool.reserve_ipv6_in(conn, target.id, vm.id, address, IpPool::VlanMatch.any, true)
                     else
                       IpPool.reserve_in(conn, target.id, vm.id, address, false)
                     end
          same_vlan = IpPool::VlanMatch.only(reserved.vlan)
          reserved6 = ipv6 && !ipv6_only ? IpPool.reserve_ipv6_in(conn, target.id, vm.id, nil, same_vlan) : nil
          held = IpPool.addresses_for(vm.id).select { |entry| entry.state == "used" }
          mac = (reserved.provider_mac || vm.mac).downcase
          extras = [] of IpPool::Address
          (held.count { |entry| !entry.ipv6? } - (ipv6_only ? 0 : 1)).times do
            extras << IpPool.reserve_in(conn, target.id, vm.id, nil, false, mac, same_vlan)
          end
          (held.count(&.ipv6?) - 1).times do
            extras << IpPool.reserve_ipv6_in(conn, target.id, vm.id, nil, same_vlan)
          end
          move_id = conn.exec(
            "INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, address_id) VALUES (?, ?, ?, ?, ?)",
            vm.id, vm.name, source.id, target.id, reserved.id
          ).last_insert_id
          {move_id, reserved, reserved6, extras}
        end
      end

      private def self.peek_address(host_id : Int64, wanted : String?, problems : Array(String), target_name : String) : IpPool::Address?
        if requested = wanted.presence
          found = IpPool.find_address?(host_id, requested)
          unless found
            problems << "#{requested} isn't in #{target_name}'s IP pool"
            return nil
          end
          problems << "#{found.address} is already in use on #{target_name}" unless found.free?
          return found
        end
        found = Hotdish.db.reader.query_one?(
          "#{IpPool::ADDRESS_SELECT} WHERE s.host_id = ? AND i.state = 'free' ORDER BY s.id, i.position LIMIT 1", host_id
        ) { |rs| IpPool::Address.from_rs(rs) }
        found
      end

      private def self.links_for(host_id : Int64, source : HostTypes::MoveInfo?, target : HostTypes::MoveInfo?) : Array(String)
        links = [] of String
        if source && target && (theirs = target.tailscale) && source.tailscale
          links << theirs
        end
        stored = Hotdish.db.reader.query_one?("SELECT address FROM hosts WHERE id = ?", host_id, as: String?)
        publics = [] of String
        stored.try(&.strip.presence).try { |value| publics << value unless tailscale?(value) }
        target.try { |info| info.addresses.each { |value| publics << value unless tailscale?(value) } }
        publics.uniq.each { |value| links << value unless links.includes?(value) }
        links
      end

      private def self.tailscale?(value : String) : Bool
        parsed = IPv4.parse?(value)
        !parsed.nil? && TAILSCALE.contains?(parsed)
      end

      private def self.probe_link(name : String, source : Host, target : Host, links : Array(String)) : HostTypes::MoveTransfer
        keys = issue_keys.call
        token = Random::Secure.urlsafe_base64(32)
        receive = HostTypes::MoveReceive.new(name, "probe", token, keys.receiver_keys, port, connect_seconds + 15, 0_i64)
        send = HostTypes::MoveSend.new(name, "probe", token, keys.sender_keys, links, port, nil, probe_seconds, connect_seconds)
        result = Channel(HostTypes::MoveTransfer | Exception).new(1)
        spawn(name: "move-probe-#{name}") do
          outcome = begin
            target.move_receive(receive, Jobs::MemoryReporter.new)
          rescue error
            error
          end
          result.send(outcome)
        end
        sent = begin
          source.move_send(send, Jobs::MemoryReporter.new)
        rescue error : Host::Error
          landed = select
          when value = result.receive
            value
          when timeout(2.seconds)
            nil
          end
          raise Error.new(landed.message || "the connection test failed") if landed.is_a?(Exception) && !landed.message.to_s.includes?("didn't connect")
          raise Error.new(error.message || "the connection test failed")
        end
        landed = select
        when value = result.receive
          value
        when timeout((connect_seconds + 30).seconds)
          raise Error.new("#{target.name} never said whether the test connection arrived")
        end
        raise Error.new(landed.message || "the connection test failed") if landed.is_a?(Exception)
        sent
      end

      private def self.status_problem(vm : VM) : String
        case vm.status
        when "provisioning" then "#{vm.name} is still being created"
        when "deleting"     then "#{vm.name} is being deleted"
        when "rescue"       then "#{vm.name} is in rescue mode. Leave rescue mode first, then move it"
        else                     "#{vm.name} failed to create. Clean it up or delete it"
        end
      end

      private def self.private_network_names(vm_id : Int64) : Array(String)
        Hotdish.db.reader.query_all(
          "SELECT n.name FROM private_network_members m JOIN private_networks n ON n.id = m.network_id WHERE m.vm_id = ? ORDER BY n.name", vm_id, as: String
        )
      end

      def self.host_name(host_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String)
      end

      def self.arch_of(host_id : Int64) : String?
        Hosts.get?(host_id).try(&.arch) || Hotdish.db.reader.query_one?("SELECT arch FROM hosts WHERE id = ?", host_id, as: String?).try(&.presence)
      end

      def self.online?(host : Host) : Bool
        host.online?
      rescue Host::Error
        false
      end

      class Gate
        @@gates = {} of Int64 => Gate
        @@mutex = Mutex.new

        def self.for(host_id : Int64) : Gate
          @@mutex.synchronize { @@gates[host_id] ||= new }
        end

        def initialize
          @slot = Channel(Nil).new(1)
        end

        def acquire(reporter : Jobs::Reporter, target : String) : Nil
          announced = false
          loop do
            select
            when @slot.send(nil)
              return
            when timeout(1.second)
              unless announced
                reporter.log("waiting for another move into #{target} to finish")
                announced = true
              end
              reporter.check_cancelled!
            end
          end
        end

        def release : Nil
          select
          when @slot.receive
          else
          end
        end
      end
    end
  end
end

require "./move/runner"
