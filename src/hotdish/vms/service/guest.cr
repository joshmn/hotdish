require "../commands/add_address"
require "../commands/change_address"
require "../commands/push_ssh_key"
require "../commands/remove_address"
require "../commands/revoke_ssh_key"
require "../commands/run_command"
require "../guest_access"
require "../guest_info"
require "../guest_network_update"
require "../guest_scripts/ssh_keys"
require "../service"
require "../netplan"
require "../guest_os"
require "../guest_network"
require "../reservations"

module Hotdish
  module VMs
    module Service
      OUTPUT_LIMIT    = 4096
      TAILSCALE_RANGE = IPv4::Cidr.parse("100.64.0.0/10")

      def self.change_ip(vm : VM, address : String?, actor : Audit::Actor, family : Int32? = nil) : Int64
        Commands::ChangeAddress.new(vm, address, actor, family).call
      end

      def self.add_ip(vm : VM, address : String?, actor : Audit::Actor, family : Int32? = nil) : Int64
        Commands::AddAddress.new(vm, address, actor, family).call
      end

      def self.remove_ip(vm : VM, address : String, actor : Audit::Actor) : Int64
        Commands::RemoveAddress.new(vm, address, actor).call
      end

      def self.run_command(vm : VM, command : String, actor : Audit::Actor) : HostTypes::ExecResult
        Commands::RunCommand.new(vm, command, actor).call
      end

      def self.push_ssh_key(vm : VM, key_id : Int64, actor : Audit::Actor) : Nil
        Commands::PushSshKey.new(vm, key_id, actor).call
      end

      def self.revoke_ssh_key(vm : VM, key_id : Int64, actor : Audit::Actor) : Nil
        Commands::RevokeSshKey.new(vm, key_id, actor).call
      end

      def self.refresh_guest_info(vm : VM) : Nil
        GuestInfo.new.refresh_guest_info(vm)
      end

      def self.tailscale_address(interfaces : Array(HostTypes::GuestInterface)) : String?
        GuestInfo.new.tailscale_address(interfaces)
      end

      def self.tailscale_ip?(address : String) : Bool
        GuestInfo.new.tailscale_ip?(address)
      end

      def self.finish_extras(host : Host, vm : VM, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter, cloud_init : Bool) : Nil
        GuestNetworkUpdate.new.finish_extras(host, vm, network, reporter, cloud_init)
      end

      def self.vm_bridge(host : Host, vm : VM) : String
        GuestNetworkUpdate.new.vm_bridge(host, vm)
      end
    end
  end
end
