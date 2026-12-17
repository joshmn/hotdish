module Hotdish
  module VMs
    class ReinstallJob
      def run_reinstall(plan : Service::ReinstallPlan, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        vm = plan.vm
        host = plan.host
        wiped = false
        begin
          network = Vlans.network_for(host, plan.spec.network, plan.address.vlan, reporter)
          spec = keep_setup(host, vm, plan.spec, reporter)
          clear_snapshots(host, vm, reporter)
          commit_reinstall(plan)
          wiped = true
          Passwords.forget(vm.id)
          GuestIntegrations.forget_all(vm.id)
          reporter.phase("removing the old disk")
          Backups::ChainReset.mark(vm.id, "reinstalled")
          begin
            if plan.keep_disks
              host.remove_domain_keeping_data_disks(vm.name)
            else
              host.remove_domain(vm.name)
            end
          rescue Host::NotFound
            reporter.log("#{vm.name} isn't on the host anymore, nothing to remove there")
          end
          if plan.keep_disks
            reporter.log("keeping #{plan.disks.size == 1 ? "1 extra disk" : "#{plan.disks.size} extra disks"}: #{plan.disks.map(&.name).join(", ")}")
          else
            reporter.log("deleted the extra disks: #{plan.disks.map(&.name).join(", ")}") unless plan.disks.empty?
            Hotdish.db.writer.exec("DELETE FROM vm_disks WHERE vm_id = ?", vm.id)
          end
          GuestCleanup.new.remove_tailscale_device(vm, reporter)
          GuestCleanup.new.forget_known_hosts(vm, reporter)
          key = Tailscale.auth_key_for(vm.name)
          reporter.log("no Tailscale key is set, so #{vm.name} won't join the tailnet") unless key
          Service.prepare_ipv6(host, network, reporter)
          uuid = host.provision(spec.copy_with(tailscale_auth_key: key, network: network), reporter)
          spec.numa.try { |pin| check_numa_kept(host, vm, pin, reporter) }
          Service.finish_reinstall(host, vm, uuid, plan.image.name, plan.address.address, actor, reporter)
        rescue error
          if wiped
            Repo.set_status(vm.id, "failed")
          else
            Repo.set_status(vm.id, vm.status)
            reporter.log("nothing was wiped, #{vm.name} is as it was")
          end
          Audit.record("vm.reinstalled", actor, vm.name, {"error" => error.message.to_s, "wiped" => wiped.to_s}, Audit::Result::Failed)
          raise error
        end
      end

      private def keep_setup(host : Host, vm : VM, spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : HostTypes::ProvisionSpec
        return spec unless vm.ready?
        config = host.vm_config(vm.name)
        cpu_mode = config.kvm ? (config.saved.passthrough? ? "host-passthrough" : "host-model") : spec.cpu_mode
        spec.copy_with(cpu_mode: cpu_mode, watchdog: config.saved.watchdog, return_memory: config.saved.return_memory, numa: numa_to_keep(vm, config, reporter))
      rescue error : Host::Error
        reporter.log("couldn't read #{vm.name}'s CPU and startup settings, so it gets the defaults: #{error.message}")
        spec
      end

      private def numa_to_keep(vm : VM, config : HostTypes::VmConfig, reporter : Jobs::Reporter) : HostTypes::NumaPin?
        placement = config.saved.placement
        return unless placement.pinned?
        nodes = config.numa_nodes || [] of HostTypes::NumaNode
        node = config.saved.numa_node(nodes)
        unless node
          reporter.log("#{vm.name}'s CPU placement was set outside Hot Dish (#{Pending.placement_label(config.saved, nodes)}), so after the reinstall it runs on any CPU. Set it again with virsh")
          return
        end
        reporter.log("keeping #{vm.name} on NUMA node #{node.id}")
        HostTypes::NumaPin.new(node.id, placement.strict?)
      end

      private def check_numa_kept(host : Host, vm : VM, pin : HostTypes::NumaPin, reporter : Jobs::Reporter) : Nil
        config = host.vm_config(vm.name)
        kept = config.numa_nodes.try { |nodes| config.saved.numa_node(nodes) }
        return if kept.try(&.id) == pin.node
        reporter.log("#{vm.name} isn't pinned to NUMA node #{pin.node} anymore, #{host.name}'s agent may be too old to keep it. Pick the node again on its Settings tab")
      rescue error : Host::Error
        reporter.log("couldn't check #{vm.name}'s CPU placement: #{error.message}")
      end

      private def clear_snapshots(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        snapshots = begin
          host.list_snapshots(vm.name)
        rescue Host::NotFound
          [] of HostTypes::SnapshotInfo
        rescue error : Host::Error
          reporter.log("couldn't list #{vm.name}'s snapshots, carrying on: #{error.message}")
          [] of HostTypes::SnapshotInfo
        end
        return if snapshots.empty?
        reporter.phase("deleting snapshots")
        reporter.log("deleting #{snapshots.size == 1 ? "1 snapshot" : "#{snapshots.size} snapshots"}, since they won't match the new disk")
        begin
          host.delete_all_snapshots(vm.name, reporter)
        rescue error : Host::Error
          raise Error.new("couldn't delete #{vm.name}'s snapshots, so nothing was wiped: #{error.message}")
        end
      end

      private def commit_reinstall(plan : Service::ReinstallPlan) : Nil
        vm = plan.vm
        Hotdish.db.transaction do |conn|
          conn.exec(<<-SQL, plan.image.id, plan.scripts.first?.try(&.id), plan.baseline ? 1 : 0, Images.username_for(plan.image), vm.id)
            UPDATE vms SET image_id = ?, script_id = ?, baseline = ?, username = ?, uuid = NULL,
              tailscale_ip = NULL, tailscale_device_id = NULL, desired_state = 'running', network_managed = 1, updated_at = unixepoch()
            WHERE id = ?
            SQL
          Scripts.assign(conn, vm.id, plan.scripts)
          conn.exec("DELETE FROM vm_iso_installs WHERE vm_id = ?", vm.id)
        end
        Repo.publish_state(vm.id)
      end
    end
  end
end
