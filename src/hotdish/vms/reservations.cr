require "json"
require "./errors"
require "./vm"
require "./service"
require "./ip_pool"
require "./locks"
require "./moving"
require "./guest_network"
require "./vlans"
require "../audit"
require "../runtime"

module Hotdish
  module VMs
    module Reservations
      Log = ::Log.for("reservations")

      CHECK_EVERY = 1.minute

      def self.refusal(name : String, address : String) : String
        "#{address} is still reserved for #{name} instead of marked as in use. Hot Dish keeps or releases it within a couple of minutes once #{name} is running and its guest agent answers, then try again"
      end

      def self.start : Nil
        Runtime.every(CHECK_EVERY, "reservations") { sweep }
      end

      def self.sweep : Nil
        ids = Hotdish.db.reader.query_all(<<-SQL, as: Int64)
          SELECT DISTINCT v.id FROM vms v JOIN ips i ON i.vm_id = v.id
          WHERE v.status = 'ready' AND i.state = 'reserved' ORDER BY v.id
          SQL
        ids.each do |id|
          settle(id)
        rescue error : Host::Error
          Log.debug { "couldn't check the reserved addresses of vm #{id} yet: #{error.message}" }
        rescue error
          Log.warn { "couldn't settle the reserved addresses of vm #{id}: #{error.message}" }
        end
      end

      def self.settle(vm_id : Int64) : Nil
        vm = Repo.find?(vm_id) || return
        return unless Locks.try_hold(vm.host_id, vm.name)
        begin
          current = Repo.find?(vm_id) || return
          return unless current.ready? && current.host_id == vm.host_id
          return if Moving.active?(current.id) || unfinished_job?(current.id)
          host = Hosts.get?(current.host_id) || return
          settle_held(host, current)
        ensure
          Locks.release(vm.host_id, vm.name)
        end
      end

      private def self.settle_held(host : Host, vm : VM) : Nil
        pending = IpPool.addresses_for(vm.id).select { |entry| entry.state == "reserved" }
        return if pending.empty?
        here, elsewhere = pending.partition { |entry| on_host?(entry, vm.host_id) }
        elsewhere.each { |entry| release(vm, entry) }
        return if here.empty?
        seen = host.guest_interfaces(vm.name).flat_map(&.addresses).compact_map { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) }
        return if seen.empty?
        here.each { |entry| seen.includes?(entry.address) ? keep(host, vm, entry) : release_unseen(vm, entry, seen) }
      end

      private def self.keep(host : Host, vm : VM, pending : IpPool::Address) : Nil
        held = IpPool.addresses_for(vm.id)
        old = replaced_by(vm.id, pending).try { |address| held.find { |entry| entry.address == address && entry.state == "used" } }
        remaining = held.reject { |entry| entry.id == old.try(&.id) || entry.id == pending.id }
        host.set_ip_filter(vm.name, vm.mac, ([pending] + remaining).map(&.address)) if GuestNetwork.managed?(vm.id)
        if old
          IpPool.complete_change(old.id, pending.id, vm.id)
        else
          IpPool.mark_used(pending.id)
        end
        finish(vm, pending, "kept", old.try(&.address))
      end

      private def self.release_unseen(vm : VM, pending : IpPool::Address, seen : Array(String)) : Nil
        used = IpPool.addresses_for(vm.id).select { |entry| entry.state == "used" }
        return unless used.any? { |entry| seen.includes?(entry.address) }
        release(vm, pending)
      end

      private def self.release(vm : VM, pending : IpPool::Address) : Nil
        IpPool.release_address(pending.id)
        finish(vm, pending, "released")
      end

      private def self.finish(vm : VM, pending : IpPool::Address, outcome : String, replaced : String? = nil) : Nil
        details = {"address" => pending.address, "outcome" => outcome}
        replaced.try { |address| details["released"] = address }
        Log.info { "#{outcome} #{pending.address}, which was still reserved for #{vm.name}" }
        Audit.record("vm.reservation_settled", Audit::Actor.system, vm.name, details)
        Repo.publish_state(vm.id)
        Vlans.cleanup_unused(vm.host_id, Audit::Actor.system)
      end

      private def self.on_host?(entry : IpPool::Address, host_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT host_id FROM subnets WHERE id = ?", entry.subnet_id, as: Int64?) == host_id
      end

      private def self.unfinished_job?(vm_id : Int64) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM jobs WHERE vm_id = ? AND status IN ('queued', 'running', 'waiting') LIMIT 1", vm_id, as: Int64).nil?
      end

      private def self.replaced_by(vm_id : Int64, pending : IpPool::Address) : String?
        row = Hotdish.db.reader.query_one?(
          "SELECT kind, params FROM jobs WHERE vm_id = ? AND kind IN ('vm.change_ip', 'vm.add_ip') ORDER BY id DESC LIMIT 1", vm_id, as: {String, String}
        )
        return unless row && row[0] == "vm.change_ip"
        params = Hash(String, String).from_json(row[1])
        params["from"]? if params["to"]? == pending.address
      rescue JSON::ParseException
        nil
      end
    end
  end
end
