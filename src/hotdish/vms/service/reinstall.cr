require "../../firewalls"
require "../service"
require "../disks"
require "../pending"
require "./guest"
require "../../backups/chain_reset"
require "../../guest_integrations"
require "../../private_networks/repo"
require "../../private_networks/netplan"
require "../../private_networks/guest_config"

module Hotdish
  module VMs
    module Service
      record ReinstallParams,
        image_id : Int64? = nil,
        os : String? = nil,
        script_ids : Array(Int64)? = nil,
        baseline : Bool? = nil,
        ssh_key_ids : Array(Int64)? = nil,
        delete_disks : Bool = false

      record ReinstallPlan,
        vm : VM,
        host : Host,
        image : Image,
        address : IpPool::Address,
        scripts : Array(Script),
        baseline : Bool,
        spec : HostTypes::ProvisionSpec,
        disks : Array(Disks::Disk),
        keep_disks : Bool

      def self.reinstall(vm : VM, params : ReinstallParams, typed_name : String, actor : Audit::Actor) : Int64
        details = {} of String => String
        guarded(vm, actor, "vm.reinstall", details, ready: false) do |current|
          raise Error.new("#{current.name} is #{current.status}, and a VM can only be reinstalled when it's ready or failed") unless current.status.in?("ready", "failed")
          raise ValidationError.new("type #{current.name} to confirm the reinstall") unless typed_name == current.name
          raise ProtectedError.new("#{current.name} is protected, so it can't be reinstalled. Turn protection off first") if current.protected?
          plan = plan_reinstall(current, params)
          details.merge!({
            "host"     => plan.host.name,
            "image"    => plan.image.name,
            "address"  => plan.address.address,
            "baseline" => plan.baseline.to_s,
            "scripts"  => plan.scripts.map(&.name).join(", "),
            "ssh_keys" => plan.spec.ssh_keys.size.to_s,
          })
          details["extra_disks"] = "#{plan.keep_disks ? "kept" : "deleted"} #{plan.disks.map(&.name).join(", ")}" unless plan.disks.empty?
          job_id = begin_reinstall(plan, actor)
          details["job_id"] = job_id.to_s
          job_id
        end
      end

      private def self.plan_reinstall(vm : VM, params : ReinstallParams) : ReinstallPlan
        raise ValidationError.new("#{vm.name} was adopted and its disk size is unknown, so it can't be reinstalled from here") if vm.disk_gb < MIN_DISK_GB
        address = IpPool.address_for(vm.id) || raise Error.new("#{vm.name} has no address in the IP pool, so it can't be reinstalled from here")
        if pending = IpPool.reserved_for(vm.id)
          raise Error.new(Reservations.refusal(vm.name, pending.address))
        end
        host = host_for(vm)
        if params.os.nil? && params.image_id.nil? && GuestOs.iso?(vm)
          raise ValidationError.new("#{vm.name} was installed from an ISO. Pick an operating system to reinstall it with")
        end
        image = resolve_image(params.os.nil? ? (params.image_id || vm.image_id) : nil, host, params.os, keep: vm.image_id)
        arch = Images.arch_for(host)
        raise ValidationError.new("#{image.name} is for #{image.arch}, but #{host.name} runs #{arch}") unless image.arch == arch
        baseline = params.baseline.nil? ? vm.baseline? : params.baseline == true
        script_ids = params.script_ids || Scripts.for_vm(vm.id).map(&.id)
        create_params = CreateParams.new(
          name: vm.name,
          host_id: vm.host_id,
          image_id: image.id,
          vcpus: vm.vcpus,
          ram_mb: vm.ram_mb,
          disk_gb: vm.disk_gb,
          address: address.address,
          ssh_key_ids: params.ssh_key_ids,
          script_ids: script_ids,
          baseline: baseline,
          protected: vm.protected?
        )
        scripts = startup_scripts(create_params)
        keys = resolve_keys(params.ssh_key_ids)
        own_dns = VmDns.for(vm.id)
        spec_address = VmDns.apply([address], own_dns).first
        spec_ipv6 = IpPool.ipv6_for(vm.id).try { |entry| VmDns.apply([entry], own_dns).first }
        spec = build_spec(vm.name, create_params, host, image, network_spec(bridge_for(host), vm.mac, spec_address, spec_ipv6), keys, scripts, Firewalls::Repo.for_vm(vm.id))
        raise ValidationError.new(host.ipv6_update_message) if spec.network.uses_ipv6? && !host.ipv6?
        disks = Disks.list(vm.id)
        keep = !params.delete_disks && !disks.empty?
        raise ValidationError.new(host.keep_data_disks_refusal) if keep && !host.keeps_data_disks?
        if keep
          spec = spec.copy_with(data_disks: disks.map { |disk| HostTypes::DataDisk.new(disk.name, disk.size_gb, disk.target, disk.formatted) })
        end
        ReinstallPlan.new(vm, host, image, address, scripts, baseline, spec, disks, keep)
      end

      private def self.begin_reinstall(plan : ReinstallPlan, actor : Audit::Actor) : Int64
        vm = plan.vm
        params = {"image" => plan.image.name, "address" => plan.address.address, "was" => vm.status}
        Repo.set_status(vm.id, "provisioning")
        begin
          enqueue_claimed("vm.reinstall", plan.host, vm.id, vm.name, actor, params) do |reporter|
            run_reinstall(plan, actor, reporter)
          end
        rescue error
          Repo.set_status(vm.id, vm.status)
          raise error
        end
      end

      private def self.run_reinstall(plan : ReinstallPlan, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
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
          remove_tailscale_device(vm, reporter)
          forget_known_hosts(vm, reporter)
          key = Tailscale.auth_key_for(vm.name)
          reporter.log("no Tailscale key is set, so #{vm.name} won't join the tailnet") unless key
          prepare_ipv6(host, network, reporter)
          uuid = host.provision(spec.copy_with(tailscale_auth_key: key, network: network), reporter)
          spec.numa.try { |pin| check_numa_kept(host, vm, pin, reporter) }
          finish_reinstall(host, vm, uuid, plan.image.name, plan.address.address, actor, reporter)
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

      def self.finish_reinstall(host : Host, vm : VM, uuid : String, image_name : String, address : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, vm.id)
        Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", vm.id)
        reapply_autostart(host, vm.id, reporter)
        warnings = restore_extra_networking(host, Repo.find?(vm.id) || vm, reporter)
        reporter.phase("reading the VM's network info")
        Repo.find?(vm.id).try { |fresh| refresh_guest_info(fresh) }
        Repo.set_status(vm.id, "ready")
        reporter.log("reinstalled #{vm.name} from #{image_name}")
        done = {"uuid" => uuid, "image" => image_name, "address" => address}
        done["warnings"] = warnings.join("; ") unless warnings.empty?
        Audit.record("vm.reinstalled", actor, vm.name, done)
      end

      def self.complete_reinstall(host : Host, vm : VM, image_name : String, address : String, actor : Audit::Actor, reporter : Jobs::Reporter, & : -> String) : Nil
        uuid = yield
        finish_reinstall(host, vm, uuid, image_name, address, actor, reporter)
      rescue error
        Repo.set_status(vm.id, "failed")
        Audit.record("vm.reinstalled", actor, vm.name, {"error" => error.message.to_s, "wiped" => "true"}, Audit::Result::Failed)
        raise error
      end

      private def self.keep_setup(host : Host, vm : VM, spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : HostTypes::ProvisionSpec
        return spec unless vm.ready?
        config = host.vm_config(vm.name)
        cpu_mode = config.kvm ? (config.saved.passthrough? ? "host-passthrough" : "host-model") : spec.cpu_mode
        spec.copy_with(cpu_mode: cpu_mode, watchdog: config.saved.watchdog, return_memory: config.saved.return_memory, numa: numa_to_keep(vm, config, reporter))
      rescue error : Host::Error
        reporter.log("couldn't read #{vm.name}'s CPU and startup settings, so it gets the defaults: #{error.message}")
        spec
      end

      private def self.numa_to_keep(vm : VM, config : HostTypes::VmConfig, reporter : Jobs::Reporter) : HostTypes::NumaPin?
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

      private def self.check_numa_kept(host : Host, vm : VM, pin : HostTypes::NumaPin, reporter : Jobs::Reporter) : Nil
        config = host.vm_config(vm.name)
        kept = config.numa_nodes.try { |nodes| config.saved.numa_node(nodes) }
        return if kept.try(&.id) == pin.node
        reporter.log("#{vm.name} isn't pinned to NUMA node #{pin.node} anymore, #{host.name}'s agent may be too old to keep it. Pick the node again on its Settings tab")
      rescue error : Host::Error
        reporter.log("couldn't check #{vm.name}'s CPU placement: #{error.message}")
      end

      private def self.clear_snapshots(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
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

      private def self.commit_reinstall(plan : ReinstallPlan) : Nil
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

      private def self.restore_extra_networking(host : Host, vm : VM, reporter : Jobs::Reporter) : Array(String)
        warnings = [] of String
        held = IpPool.addresses_for(vm.id).select { |entry| entry.state == "used" }
        extras = Networking.split(held).try(&.[2]) || [] of IpPool::Address
        memberships = PrivateNetworks::Repo.memberships(vm.id)
        return warnings if extras.empty? && memberships.empty?

        wrote = false
        unless extras.empty?
          reporter.phase("adding the extra addresses back")
          begin
            write_network(host, vm, held)
            wrote = true
          rescue error
            warnings << "couldn't write the network config for the extra addresses: #{error.message}"
          end
        end

        memberships.each do |member|
          network = PrivateNetworks::Repo.find?(member.network_id)
          next unless network
          reporter.phase("putting #{vm.name} back on #{network.name}")
          begin
            host.ensure_private_network(network.key)
            host.attach_private_nic(vm.name, network.key, member.mac)
            profile = GuestOs.require!(vm, "put it back on its private networks")
            PrivateNetworks::GuestConfig.write(host, vm.name, profile, network, member.address, member.mac)
            wrote = true
          rescue error
            warnings << "couldn't put #{vm.name} back on #{network.name}: #{error.message}"
          end
        end

        if wrote
          reporter.phase("applying the network config")
          begin
            apply_network(host, vm, reporter)
          rescue error
            warnings << error.message.to_s
          end
          extras.each do |entry|
            warnings << "#{vm.name} didn't show #{entry.address} after the reinstall" unless wait_for_address(host, vm.name, entry.address)
          end
        end

        unless extras.empty?
          begin
            host.set_ip_filter(vm.name, vm.mac, held.map(&.address))
          rescue error
            warnings << "couldn't update the traffic filter for the extra addresses: #{error.message}"
          end
        end

        warnings.each { |warning| reporter.log(warning) }
        warnings
      end
    end
  end
end
