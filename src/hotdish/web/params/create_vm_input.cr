module Hotdish
  module Web
    module Params
      class CreateVmInput
        def create(fields : Fields, choice : PasswordChoice) : Hotdish::VMs::Service::CreateParams
          Hotdish::VMs::Service::CreateParams.new(
            name: Params.text(fields, "name") || "",
            host_id: References.new.host_id(fields),
            image_id: References.new.image_id(fields),
            vcpus: Params.int32(Params.text(fields, "vcpus", "cpu", "cpus"), "vCPUs") || Hotdish::Settings.int("vm.vcpus"),
            ram_mb: Params.ram_mb(Params.text(fields, "ram_mb", "ram")) || Hotdish::Settings.int("vm.ram_mb").to_i64,
            disk_gb: Params.disk_gb(Params.text(fields, "disk_gb", "disk")) || Hotdish::Settings.int("vm.disk_gb").to_i64,
            address: AddressInput.new.address(fields),
            ssh_key_ids: References.new.ssh_key_ids(fields),
            script_ids: References.new.script_ids(fields),
            baseline: Params.bool(Params.text(fields, "baseline"), Hotdish::Settings.bool("vm.baseline_default")),
            protected: Params.bool(Params.text(fields, "protected"), true),
            private_network_ids: References.new.private_network_ids(fields),
            firewall_ids: References.new.firewall_ids(fields),
            password: choice.password,
            password_hash: choice.password_hash,
            ssh_password: Params.bool(Params.text(fields, "ssh_password"), false),
            ip_version: AddressInput.new.ip_version(fields),
            address6: Params.text(fields, "address6", "ipv6"),
            os: Params.text(fields, "os"),
            extra_ipv4: Params.int32(Params.text(fields, "extra_ipv4"), "Extra IPv4 addresses") || 0,
            extra_ipv6: Params.int32(Params.text(fields, "extra_ipv6"), "Extra IPv6 addresses") || 0,
            extra_addresses: Params.words(fields, "extra_addresses")
          )
        end
      end
    end
  end
end
