require "./errors"
require "./vm"
require "./ip_pool"
require "./service"
require "./move"
require "./rescue"
require "../firewalls"
require "../private_networks"
require "../backups/drill_leftovers"

module Hotdish
  module VMs
    module Reconciler
      INTERRUPTED = "interrupted by restart"

      class_property boot_at : Int64 = Time.utc.to_unix

      def self.run_on_boot : Nil
        Jobs.orphaned.each { |job| reconcile_safely(job) if Hosts.get?(job.host_id) }
        Move.settle_leftovers
        Service.clear_stranded_imports(boot_at)
        Hosts.all.each { |host| Backups::DrillLeftovers.sweep(host.id) }
      end

      def self.reconcile_host(host_id : Int64) : Nil
        return unless Hosts.get?(host_id)
        Jobs.orphaned.each { |job| reconcile_safely(job) if job.host_id == host_id }
        Move.settle_leftovers(host_id)
        Backups::DrillLeftovers.sweep(host_id)
      end

      def self.reconcile_job(job : Jobs::Job) : Nil
        reconcile(job)
      rescue error
        Log.error(exception: error) { "couldn't reconcile job #{job.id}" }
        Jobs.finish(job.id, "failed", INTERRUPTED)
      end

      private def self.reconcile_safely(job : Jobs::Job) : Nil
        return unless job.created_at < boot_at
        return if Jobs::Resume.holding?(job.id)
        reconcile(job)
      rescue error
        Log.error(exception: error) { "couldn't reconcile job #{job.id}" }
        Jobs.finish(job.id, "failed", INTERRUPTED)
      end

      private def self.reconcile(job : Jobs::Job) : Nil
        vm = job.vm_id.try { |id| Repo.find?(id) }
        reporter = Jobs::DatabaseReporter.new(job.id)
        reporter.log(INTERRUPTED)
        if vm
          case job.kind
          when "vm.create"
            reporter.log("the post-boot steps (startup scripts, tailscale) may not have run. Clean up #{vm.name} and create it again")
            Repo.set_status(vm.id, "failed")
          when "vm.reinstall"
            if vm.uuid
              reporter.log("the reinstall stopped before it wiped the disk, so #{vm.name} is as it was")
              Repo.set_status(vm.id, Service.status_before_reinstall(job))
            else
              reporter.log("the reinstall stopped partway through. Clean up #{vm.name} and create it again")
              Repo.set_status(vm.id, "failed")
            end
          when "vm.delete", "vm.cleanup"
            Repo.set_status(vm.id, "failed")
          when "vm.change_ip"
            settle_ip_change(vm, job, reporter)
          when "vm.add_ip"
            settle_added_ip(vm, job, reporter)
          when "vm.remove_ip"
            settle_removed_ip(vm, job, reporter)
          when "vm.dns"
            Service.settle_dns(vm, job, reporter)
          when "vm.take_network"
            Service.settle_take_network(vm, job, reporter)
          when "vm.restart"
            Service.settle_restart(vm, job, reporter)
          when "private_network.join"
            PrivateNetworks::Service.settle_join(vm, job, reporter)
          when "vm.move"
            if Move.settle_interrupted(vm, job, reporter)
              Jobs.finish(job.id, "succeeded")
              return
            end
          when "vm.rescue", "vm.rescue_boot", "vm.rescue_leave"
            Rescue.interrupted(vm, reporter)
          end
          Audit.record(job.kind, job.audit_actor, vm.name, {"error" => INTERRUPTED, "job_id" => job.id.to_s}, Audit::Result::Failed)
        end
        Service.settle_import(job, reporter) if job.kind == "vm.import"
        Jobs.finish(job.id, "failed", INTERRUPTED)
        resume_firewall(job, reporter) if job.kind.in?("vm.firewall", "firewall.apply")
      end

      private def self.resume_firewall(job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        Firewalls::Service.resume(job)
        reporter.log("queued the firewall update again")
      rescue error
        reporter.log("couldn't queue the firewall update again: #{error.message}")
      end

      private def self.settle_ip_change(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        pending = IpPool.reserved_for(vm.id)
        return unless pending
        old = IpPool.addresses_for(vm.id).find { |entry| entry.family == pending.family && entry.id != pending.id && entry.state == "used" }
        host = Hosts.get(job.host_id)
        interfaces = begin
          host.guest_interfaces(vm.name)
        rescue Host::Error
          [] of HostTypes::GuestInterface
        end
        seen = interfaces.flat_map(&.addresses).map { |entry| text = IPv4.strip_prefix(entry); IPv6.normalize_any(text) || text }
        if seen.empty?
          reporter.log("the guest agent isn't answering, so #{pending.address} stays reserved next to the current address until Hot Dish can check")
        elsif seen.includes?(pending.address) && old && old.id != pending.id
          extras = IpPool.addresses_for(vm.id).reject { |entry| entry.id == old.id || entry.id == pending.id }
          host.set_ip_filter(vm.name, vm.mac, ([pending] + extras).map(&.address))
          IpPool.complete_change(old.id, pending.id, vm.id)
          reporter.log("#{vm.name} already uses #{pending.address}, so Hot Dish finished the change and released #{old.address}")
        elsif old.nil? || seen.includes?(old.address)
          IpPool.release_address(pending.id)
          reporter.log("#{vm.name} still uses its old address, so Hot Dish released #{pending.address}")
        else
          reporter.log("#{vm.name} shows neither #{pending.address} nor its old address, so both stay reserved")
        end
      rescue error : Host::Error
        reporter.log("couldn't settle the address change: #{error.message}")
      end

      private def self.settle_removed_ip(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        address = JSON.parse(job.params)["address"]?.try(&.as_s?) || return
        held = IpPool.addresses_for(vm.id)
        target = held.find { |entry| entry.address == address && !entry.is_primary } || return
        remaining = held.reject { |entry| entry.id == target.id }
        host = Hosts.get(job.host_id)
        seen = host.guest_interfaces(vm.name).flat_map(&.addresses).compact_map { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) }
        if seen.includes?(target.address)
          host.set_ip_filter(vm.name, vm.mac, held.map(&.address))
          reporter.log("#{vm.name} still uses #{target.address}, so Hot Dish kept it. Remove it again to finish")
        elsif remaining.any? { |entry| seen.includes?(entry.address) }
          host.set_ip_filter(vm.name, vm.mac, remaining.map(&.address))
          IpPool.release_address(target.id)
          reporter.log("#{vm.name} no longer uses #{target.address}, so Hot Dish finished removing it")
        else
          reporter.log("Hot Dish couldn't tell which addresses #{vm.name} uses, so #{target.address} stays on it. Remove it again to finish")
        end
      rescue error : Host::Error
        reporter.log("couldn't settle the removed address, remove it again to finish: #{error.message}")
      end

      private def self.settle_added_ip(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        pending = IpPool.reserved_for(vm.id)
        return unless pending
        host = Hosts.get(job.host_id)
        interfaces = begin
          host.guest_interfaces(vm.name)
        rescue Host::Error
          [] of HostTypes::GuestInterface
        end
        seen = interfaces.flat_map(&.addresses).map { |entry| text = IPv4.strip_prefix(entry); IPv6.normalize_any(text) || text }
        if seen.empty?
          reporter.log("the guest agent isn't answering, so #{pending.address} stays reserved until Hot Dish can check")
        elsif seen.includes?(pending.address)
          host.set_ip_filter(vm.name, vm.mac, IpPool.addresses_for(vm.id).map(&.address))
          IpPool.mark_used(pending.id)
          reporter.log("#{vm.name} already uses #{pending.address}, so Hot Dish finished adding it")
        else
          IpPool.release_address(pending.id)
          reporter.log("#{vm.name} never got #{pending.address}, so Hot Dish released it")
        end
      rescue error : Host::Error
        reporter.log("couldn't settle the added address: #{error.message}")
      end
    end
  end
end
