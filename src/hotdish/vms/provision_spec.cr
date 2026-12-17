module Hotdish
  module VMs
    class ProvisionSpec
      def startup_scripts(params : Service::CreateParams) : Array(Script)
        scripts = Scripts.ordered(params.script_ids)
        params.baseline ? scripts.reject(&.builtin?) : scripts
      end

      def validate_sizes(params : Service::CreateParams) : Nil
        raise ValidationError.new("vCPUs must be between 1 and #{Service::MAX_VCPUS}") unless params.vcpus >= 1 && params.vcpus <= Service::MAX_VCPUS
        raise ValidationError.new("RAM must be at least #{Service::MIN_RAM_MB} MB") if params.ram_mb < Service::MIN_RAM_MB
        raise ValidationError.new("disk must be at least #{Service::MIN_DISK_GB} GB") if params.disk_gb < Service::MIN_DISK_GB
      end

      def resolve_keys(ids : Array(Int64)?) : Array(SSHKeys::Key)
        all = SSHKeys.all
        return all unless ids
        ids.uniq.map { |id| all.find { |key| key.id == id } || raise ValidationError.new("SSH key #{id} doesn't exist") }
      end

      def resolve_image(image_id : Int64?, host : Host, os : String? = nil, keep : Int64? = nil) : Image
        arch = Images.arch_for(host)
        image = if os_id = os.try(&.strip.presence)
                  choice = Systems.find?(os_id) || raise ValidationError.new("there's no operating system called #{os_id}. List them with GET /api/v1/os")
                  found = Images.for_os_any?(choice.id, arch) || raise ValidationError.new("#{choice.label} isn't available for #{arch} hosts like #{host.name}")
                  check_turned_on!(found, keep)
                  found
                elsif image_id
                  found = Images.find?(image_id) || raise ValidationError.new("there's no image with that id")
                  check_turned_on!(found, keep)
                  found
                else
                  Images.default_for(arch) || raise ValidationError.new("there's no enabled #{arch} image to create the VM from")
                end
        check_os_support!(host, image)
        image
      end

      def check_turned_on!(image : Image, keep : Int64? = nil) : Nil
        return if image.enabled? || image.id == keep
        raise ValidationError.new("#{Images.label_for(image)} is turned off. Turn it on under Images or pick a different system")
      end

      def check_os_support!(host : Host, image : Image) : Nil
        label = Images.label_for(image)
        if image.custom? && !host.supports?("images")
          raise ValidationError.new("update #{host.name} first, its agent is too old to download your own images like #{label}")
        end
        return if image.family == "ubuntu"
        return if host.supports?("os_profiles")
        raise ValidationError.new("update #{host.name} first, its agent is too old to make anything but Ubuntu VMs, so it can't use #{label}")
      end

      def check_ip_version!(params : Service::CreateParams) : Nil
        unless Service::IP_VERSIONS.includes?(params.ip_version)
          raise ValidationError.new("ip_version must be both, ipv4 or ipv6")
        end
        if params.ip_version == "ipv6" && params.address.presence
          raise ValidationError.new("IPv6-only VMs don't get an IPv4 address, so leave it empty")
        end
        if params.ip_version == "ipv4" && params.address6.presence
          raise ValidationError.new("IPv4-only VMs don't get an IPv6 address, so leave it empty")
        end
        if (wanted = params.address6.presence) && !IPv6.valid?(wanted)
          raise ValidationError.new("#{wanted.strip} isn't an IPv6 address")
        end
        check_extras!(params)
      end

      private def check_extras!(params : Service::CreateParams) : Nil
        raise ValidationError.new("the number of extra IPv4 addresses can't be negative") if params.extra_ipv4 < 0
        raise ValidationError.new("the number of extra IPv6 addresses can't be negative") if params.extra_ipv6 < 0
        params.extra_addresses.each do |text|
          raise ValidationError.new("#{text.strip.inspect} isn't an IP address") unless IPv6.normalize_any(text)
        end
        if params.extra_addresses.compact_map { |text| IPv6.normalize_any(text) }.uniq.size != params.extra_addresses.size
          raise ValidationError.new("each extra address can only be listed once")
        end
        if params.ip_version == "ipv6" && params.count4 > 0
          raise ValidationError.new("IPv6-only VMs don't get IPv4 addresses at first. Pick both, or add IPv4 addresses once the VM is running")
        end
        if params.ip_version == "ipv4" && params.count6 > 0
          raise ValidationError.new("IPv4-only VMs don't get IPv6 addresses. Pick both to give it extra IPv6 addresses")
        end
        main4 = params.address.presence.try { |text| IPv6.normalize_any(text) }
        if main4 && params.extras4.includes?(main4)
          raise ValidationError.new("#{main4} is already the main address, so it can't be an extra one too")
        end
        main6 = params.address6.presence.try { |text| IPv6.normalize_any(text) }
        if main6 && params.extras6.includes?(main6)
          raise ValidationError.new("#{main6} is already the IPv6 address, so it can't be an extra one too")
        end
        total = (params.ip_version == "both" ? 2 : 1) + params.count4 + params.count6
        if total > Networking::MAX_ADDRESSES
          raise ValidationError.new("a VM can have at most #{Networking::MAX_ADDRESSES} addresses")
        end
      end

      def build_spec(name : String, params : Service::CreateParams, host : Host, image : Image, network : HostTypes::NetworkSpec, keys : Array(SSHKeys::Key), chosen : Array(Script), firewalls : Array(Firewalls::Firewall)) : HostTypes::ProvisionSpec
        scripts = [] of HostTypes::StartupScript
        if params.baseline
          baseline = Scripts.baseline
          scripts << HostTypes::StartupScript.new(baseline.name, baseline.body)
        end
        chosen.each { |script| scripts << HostTypes::StartupScript.new(script.name, script.body) }
        image_spec = Images.to_spec(image)
        limits = Limits.for_name(name)
        Limits.check_host!(host, limits)
        HostTypes::ProvisionSpec.new(
          name: name,
          vcpus: params.vcpus,
          ram_mb: params.ram_mb,
          disk_gb: params.disk_gb,
          image: image_spec,
          network: network,
          username: image_spec.username,
          ssh_keys: keys.map(&.public_key),
          hotdish_public_key: Keys.ssh_public_key,
          tailscale_auth_key: nil,
          startup_scripts: scripts,
          virt_type: Settings.string("host.virt_type"),
          firewall_rules: Firewalls::Repo.rules_for(firewalls.map(&.id)).try { |rules| rules.map(&.to_host).uniq },
          limits: limits.none? ? nil : limits,
          watchdog: Settings.bool("vm.watchdog"),
          cpu_mode: HostDefaults.cpu_mode(host.id),
          return_memory: HostDefaults.return_memory?(host.id)
        )
      end
    end
  end
end
