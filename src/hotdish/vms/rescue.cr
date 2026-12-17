require "./rescue_repository"
require "./rescue_system"
require "./commands/enter_rescue"
require "./commands/boot_rescue"
require "./commands/leave_rescue"
require "./shutdown_wait"
require "json"
require "./service"
require "./rescue_steps"

module Hotdish
  module VMs
    module Rescue
      DISK_DEVICE      = "/dev/vdb"
      PARTITION        = "/dev/vdb1"
      ARCHES           = Set{"amd64", "arm64"}
      PASSWORD_LETTERS = "abcdefghjkmnpqrstuvwxyz23456789"
      INTERRUPTED      = "interrupted by a panel restart"

      record Session,
        vm_id : Int64,
        phase : String,
        was_running : Bool,
        error : String?,
        started_by : String,
        started_at : Int64,
        updated_at : Int64 do
        include JSON::Serializable

        def ready? : Bool
          phase == "ready"
        end

        def stuck? : Bool
          phase == "stuck"
        end

        def working? : Bool
          phase.in?("entering", "booting", "leaving")
        end
      end

      def self.find?(vm_id : Int64) : Session?
        RescueRepository.new.find?(vm_id)
      end

      def self.password(vm_id : Int64) : String?
        RescueRepository.new.password(vm_id)
      end

      def self.new_password : String
        RescueSystem.new.new_password
      end

      def self.enter(vm : VM, stop : Bool, actor : Audit::Actor) : Int64
        Commands::EnterRescue.new(vm, stop, actor).call
      end

      def self.boot(vm : VM, actor : Audit::Actor) : Int64
        Commands::BootRescue.new(vm, actor).call
      end

      def self.leave(vm : VM, actor : Audit::Actor) : Int64
        Commands::LeaveRescue.new(vm, actor).call
      end

      def self.interrupted(vm : VM, reporter : Jobs::Reporter) : Nil
        RescueRepository.new.interrupted(vm, reporter)
      end

      def self.rescue_image(vm : VM, host : Host) : Image
        RescueSystem.new.rescue_image(vm, host)
      end

      def self.build_spec(vm : VM, host : Host, image : Image, password : String) : HostTypes::RescueSpec
        RescueSystem.new.build_spec(vm, host, image, password)
      end
    end
  end
end
