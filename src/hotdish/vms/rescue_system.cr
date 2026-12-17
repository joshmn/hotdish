module Hotdish
  module VMs
    class RescueSystem
      def rescue_image(vm : VM, host : Host) : Image
        arch = Images.arch_for(host)
        unless Rescue::ARCHES.includes?(arch)
          raise Error.new("rescue mode only works on amd64 and arm64 hosts, and #{host.name} is #{arch}")
        end
        own = Images.find?(vm.image_id)
        return own if own && own.arch == arch && own.family == "ubuntu" && !own.custom?
        Images.default_for(arch).try { |image| return image if image.family == "ubuntu" && !image.custom? }
        Images.for_os_any?(OsProfiles::DEFAULT_ID, arch).try { |image| return image } if Images.default_for(arch).try(&.custom?)
        raise Error.new("there's no Ubuntu #{arch} image to boot the rescue system from. Add one, or turn one on, under Images first")
      end

      def build_spec(vm : VM, host : Host, image : Image, password : String) : HostTypes::RescueSpec
        keys = SSHKeys.all.map(&.public_key)
        begin
          keys << Keys.ssh_public_key
        rescue
        end
        network = IpPool.address_for(vm.id).try do |address|
          HostTypes::NetworkSpec.new("", vm.mac, address.address, address.prefix, address.gateway, address.dns, address.on_link)
        end
        HostTypes::RescueSpec.new(RescueSteps.login(vm), password, keys, Images.to_spec(image), network, Settings.string("host.virt_type"))
      end

      def new_password : String
        Array.new(4) { Array.new(4) { Rescue::PASSWORD_LETTERS[Random::Secure.rand(Rescue::PASSWORD_LETTERS.size)] }.join }.join("-")
      end
    end
  end
end
