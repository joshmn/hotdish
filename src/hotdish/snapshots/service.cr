require "./commands/create"
require "./commands/revert"
require "./commands/delete"
require "./guard"
require "./snapshot_name"
require "./queries/listing"
require "../vms/service"
require "../jobs/runner"
require "./errors"
require "../backups/chain_reset"
require "./store"
require "./moved_network"

module Hotdish
  module Snapshots
    module Service
      MAX_PER_VM      =   5
      MAX_DESCRIPTION = 200
      NAME_PATTERN    = /\Ahd-\d{8}T\d{6}Z\z/

      class_property sync_wait : Time::Span = 20.seconds

      record Created, snapshot : HostTypes::SnapshotInfo?, job_id : Int64, name : String = ""

      def self.list(vm : VMs::VM) : Array(HostTypes::SnapshotInfo)
        Queries::Listing.new.list(vm)
      end

      def self.frozen?(vm : VMs::VM) : Bool
        Queries::Listing.new.frozen?(vm)
      end

      def self.generated_name(taken : Array(String), now : Time = Time.utc) : String
        SnapshotName.new.generated_name(taken, now)
      end

      def self.clean_description(text : String?) : String
        SnapshotName.new.clean_description(text)
      end

      def self.create(vm : VMs::VM, description : String?, actor : Audit::Actor, automatic : Bool = false) : Created
        Commands::Create.new.create(vm, description, actor, automatic)
      end

      def self.create_without_waiting(vm : VMs::VM, description : String?, actor : Audit::Actor) : Created
        Commands::Create.new.create_without_waiting(vm, description, actor)
      end

      def self.revert(vm : VMs::VM, snapshot : String, typed_name : String?, actor : Audit::Actor) : Int64
        Commands::Revert.new(vm, snapshot, typed_name, actor).call
      end

      def self.delete(vm : VMs::VM, snapshot : String, actor : Audit::Actor) : Int64
        Commands::Delete.new(vm, snapshot, actor).call
      end

      def self.host_for(vm : VMs::VM) : Host
        Guard.new.host_for(vm)
      end
    end
  end
end
