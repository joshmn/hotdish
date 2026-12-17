module Hotdish
  module VMs
    module Commands
      class Create
        def initialize(@params : Service::CreateParams, @actor : Audit::Actor)
        end

        def call : {VM, Int64}
          create_checked(@params, @actor)
        rescue error : Error
          Audit.record("vm.create", @actor, @params.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        rescue error : Host::Error
          Audit.record("vm.create", @actor, @params.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise Error.new("couldn't reach the host: #{error.message}")
        end

        private def create_checked(params : Service::CreateParams, actor : Audit::Actor) : {VM, Int64}
          name = params.name.strip
          raise ValidationError.new(Names::RULES) unless Names.valid?(name)
          raise ValidationError.new("there's already a VM named #{name}") if Repo.find_by_name?(name)
          ProvisionSpec.new.validate_sizes(params)
          scripts = ProvisionSpec.new.startup_scripts(params)
          keys = ProvisionSpec.new.resolve_keys(params.ssh_key_ids)
          networks = private_networks_for(params)
          if params.host_id.nil? && (first = networks.first?)
            params = params.copy_with(host_id: first.host_id)
          end
          firewalls = Firewalls::Service.resolve(params.firewall_ids)
          password_hash = create_password_hash(params)
          ProvisionSpec.new.check_ip_version!(params)
          placement = params.placement_requirements

          host, image, vm_id, address, mac, skipped_v6 = Service.create_lock.synchronize do
            chosen = Placement.select!(Hosts.all, placement)
            raise ValidationError.new("#{chosen.name} already has a VM named #{name} that Hot Dish doesn't manage. Adopt it from Settings, Drift instead") if chosen.domain(name)
            chosen_image = ProvisionSpec.new.resolve_image(params.image_id, chosen, params.os)
            v6_note = Placement.ipv6_note(chosen, placement)
            wanted = v6_note ? params.copy_with(ip_version: "ipv4", address6: nil) : params
            new_id, reserved, new_mac = CreateReservation.new.insert_vm(name, wanted, chosen, chosen_image, scripts, firewalls, keys)
            {chosen, chosen_image, new_id, reserved, new_mac, v6_note}
          end

          begin
            raise ValidationError.new(host.passwords_too_old) if password_hash && !host.sets_vm_passwords?
            network = Networking.network_spec_for(vm_id, mac, Service.bridge_for(host)) || raise Error.new("the addresses reserved for #{name} went missing")
            spec = ProvisionSpec.new.build_spec(name, params, host, image, network, keys, scripts, firewalls)
            spec = spec.copy_with(password_hash: password_hash, ssh_password: params.ssh_password) if password_hash
            Passwords.record(vm_id, "set", params.ssh_password) if password_hash
            job_id = Provisioning.new.enqueue_create(host, vm_id, spec, address, networks, actor, skipped_v6)
          rescue error
            CreateReservation.new.abort_create(vm_id)
            raise error
          end

          Audit.record("vm.create", actor, name, {
            "host"      => host.name,
            "image"     => image.name,
            "address"   => address.address,
            "ipv6"      => IpPool.ipv6_for(vm_id).try(&.address) || "",
            "extra"     => (Networking.split(IpPool.addresses_for(vm_id)).try(&.[2]) || [] of IpPool::Address).map(&.address).join(", "),
            "vcpus"     => params.vcpus.to_s,
            "ram_mb"    => params.ram_mb.to_s,
            "disk_gb"   => params.disk_gb.to_s,
            "protected" => params.protected.to_s,
            "baseline"  => params.baseline.to_s,
            "scripts"   => scripts.map(&.name).join(", "),
            "firewalls" => firewalls.map(&.name).join(", "),
            "job_id"    => job_id.to_s,
          }.merge(Provisioning.new.create_extras(address, networks)).merge(password_details(password_hash, params.ssh_password)))
          {Repo.find!(vm_id), job_id}
        end

        private def create_password_hash(params : Service::CreateParams) : String?
          hash = Passwords.hash_from(params.password, params.password_hash)
          if params.ssh_password && hash.nil?
            raise ValidationError.new("SSH password login is on but no password is set. Set one, or turn SSH password login off")
          end
          hash
        end

        private def password_details(password_hash : String?, ssh_password : Bool) : Hash(String, String)
          return {} of String => String unless password_hash
          details = {"password" => "set"}
          details["ssh_password"] = "on" if ssh_password
          details
        end

        private def private_networks_for(params : Service::CreateParams) : Array(PrivateNetworks::Network)
          networks = params.private_network_ids.uniq.map do |id|
            PrivateNetworks::Repo.find?(id) || raise ValidationError.new("private network #{id} doesn't exist")
          end
          return networks if networks.empty?
          if wanted = params.host_id
            if stray = networks.find { |network| network.host_id != wanted }
              raise ValidationError.new("private network #{stray.name} is on a different host. A VM can only join private networks on its own host")
            end
          elsif networks.map(&.host_id).uniq.size > 1
            raise ValidationError.new("those private networks live on different hosts. A VM can only join private networks on its own host")
          end
          networks
        end
      end
    end
  end
end
