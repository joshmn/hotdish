module Hotdish
  module VMs
    module Commands
      class Reinstall
        def initialize(@vm : VM, @params : Service::ReinstallParams, @typed_name : String, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          details = {} of String => String
          Service.guarded(vm, @actor, "vm.reinstall", details, ready: false) do |current|
            raise Error.new("#{current.name} is #{current.status}, and a VM can only be reinstalled when it's ready or failed") unless current.status.in?("ready", "failed")
            raise ValidationError.new("type #{current.name} to confirm the reinstall") unless @typed_name == current.name
            raise ProtectedError.new("#{current.name} is protected, so it can't be reinstalled. Turn protection off first") if current.protected?
            plan = plan_reinstall(current, @params)
            details.merge!({
              "host"     => plan.host.name,
              "image"    => plan.image.name,
              "address"  => plan.address.address,
              "baseline" => plan.baseline.to_s,
              "scripts"  => plan.scripts.map(&.name).join(", "),
              "ssh_keys" => plan.spec.ssh_keys.size.to_s,
            })
            details["extra_disks"] = "#{plan.keep_disks ? "kept" : "deleted"} #{plan.disks.map(&.name).join(", ")}" unless plan.disks.empty?
            job_id = begin_reinstall(plan, @actor)
            details["job_id"] = job_id.to_s
            job_id
          end
        end

        private def plan_reinstall(vm : VM, params : Service::ReinstallParams) : Service::ReinstallPlan
          raise ValidationError.new("#{vm.name} was adopted and its disk size is unknown, so it can't be reinstalled from here") if vm.disk_gb < Service::MIN_DISK_GB
          address = IpPool.address_for(vm.id) || raise Error.new("#{vm.name} has no address in the IP pool, so it can't be reinstalled from here")
          if pending = IpPool.reserved_for(vm.id)
            raise Error.new(Reservations.refusal(vm.name, pending.address))
          end
          host = Service.host_for(vm)
          if params.os.nil? && params.image_id.nil? && GuestOs.iso?(vm)
            raise ValidationError.new("#{vm.name} was installed from an ISO. Pick an operating system to reinstall it with")
          end
          image = ProvisionSpec.new.resolve_image(params.os.nil? ? (params.image_id || vm.image_id) : nil, host, params.os, keep: vm.image_id)
          arch = Images.arch_for(host)
          raise ValidationError.new("#{image.name} is for #{image.arch}, but #{host.name} runs #{arch}") unless image.arch == arch
          baseline = params.baseline.nil? ? vm.baseline? : params.baseline == true
          script_ids = params.script_ids || Scripts.for_vm(vm.id).map(&.id)
          create_params = Service::CreateParams.new(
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
          scripts = ProvisionSpec.new.startup_scripts(create_params)
          keys = ProvisionSpec.new.resolve_keys(params.ssh_key_ids)
          own_dns = VmDns.for(vm.id)
          spec_address = VmDns.apply([address], own_dns).first
          spec_ipv6 = IpPool.ipv6_for(vm.id).try { |entry| VmDns.apply([entry], own_dns).first }
          spec = ProvisionSpec.new.build_spec(vm.name, create_params, host, image, Service.network_spec(Service.bridge_for(host), vm.mac, spec_address, spec_ipv6), keys, scripts, Firewalls::Repo.for_vm(vm.id))
          raise ValidationError.new(host.ipv6_update_message) if spec.network.uses_ipv6? && !host.ipv6?
          disks = Disks.list(vm.id)
          keep = !params.delete_disks && !disks.empty?
          raise ValidationError.new(host.keep_data_disks_refusal) if keep && !host.keeps_data_disks?
          if keep
            spec = spec.copy_with(data_disks: disks.map { |disk| HostTypes::DataDisk.new(disk.name, disk.size_gb, disk.target, disk.formatted) })
          end
          Service::ReinstallPlan.new(vm, host, image, address, scripts, baseline, spec, disks, keep)
        end

        private def begin_reinstall(plan : Service::ReinstallPlan, actor : Audit::Actor) : Int64
          vm = plan.vm
          params = {"image" => plan.image.name, "address" => plan.address.address, "was" => vm.status}
          Repo.set_status(vm.id, "provisioning")
          begin
            Service.enqueue_claimed("vm.reinstall", plan.host, vm.id, vm.name, actor, params) do |reporter|
              ReinstallJob.new.run_reinstall(plan, actor, reporter)
            end
          rescue error
            Repo.set_status(vm.id, vm.status)
            raise error
          end
        end
      end
    end
  end
end
