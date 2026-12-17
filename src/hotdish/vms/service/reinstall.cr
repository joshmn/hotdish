require "../commands/reinstall"
require "../guest_network_update"
require "../reinstall_job"
require "../finish_reinstall"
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
        Commands::Reinstall.new(vm, params, typed_name, actor).call
      end

      def self.finish_reinstall(host : Host, vm : VM, uuid : String, image_name : String, address : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        FinishReinstall.new(host, vm, image_name, address, actor, reporter).call(uuid)
      end

      def self.complete_reinstall(host : Host, vm : VM, image_name : String, address : String, actor : Audit::Actor, reporter : Jobs::Reporter, & : -> String) : Nil
        uuid = yield
        finish_reinstall(host, vm, uuid, image_name, address, actor, reporter)
      rescue error
        Repo.set_status(vm.id, "failed")
        Audit.record("vm.reinstalled", actor, vm.name, {"error" => error.message.to_s, "wiped" => "true"}, Audit::Result::Failed)
        raise error
      end

      def self.restore_extra_networking(host : Host, vm : VM, reporter : Jobs::Reporter) : Array(String)
        GuestNetworkUpdate.new.restore_extra_networking(host, vm, reporter)
      end
    end
  end
end
