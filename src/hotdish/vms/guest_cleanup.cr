module Hotdish
  module VMs
    class GuestCleanup
      def remove_tailscale_device(vm : VM, reporter : Jobs::Reporter) : Nil
        client = Tailscale.client?
        return unless client
        if device_id = vm.tailscale_device_id
          client.delete_device(device_id)
          reporter.log("deleted #{vm.name}'s Tailscale device")
          return
        end
        tailscale_ip = vm.tailscale_ip
        device = client.find_by_hostname(vm.name)
        if device && tailscale_ip && device.addresses.includes?(tailscale_ip)
          client.delete_device(device.id)
          reporter.log("deleted #{vm.name}'s Tailscale device")
        elsif device
          reporter.log("there's a Tailscale device named #{vm.name} but it doesn't have this VM's address, so it was left alone")
        else
          reporter.log("no Tailscale device named #{vm.name} to delete")
        end
      rescue error
        reporter.log("couldn't delete #{vm.name}'s Tailscale device: #{error.message}")
      end

      def forget_known_hosts(vm : VM, reporter : Jobs::Reporter) : Nil
        path = Keys.known_hosts_path
        return unless File.exists?(path)
        ([vm.tailscale_ip] + Repo.addresses(vm.id).map(&.address)).compact.uniq.each do |address|
          Shell.run("ssh-keygen", ["-R", address, "-f", path])
        end
        File.delete?("#{path}.old")
      rescue error
        reporter.log("couldn't clean #{vm.name} out of known_hosts: #{error.message}")
      end
    end
  end
end
