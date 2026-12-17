require "./commands/create"
require "./commands/power"
require "./commands/remove"
require "./commands/set_protected"
require "./commands/update_notes"
require "./create_reservation"
require "./guest_cleanup"
require "./provision_spec"
require "./provisioning"
require "./finish_create"
require "./repository"
require "../mac_address"
require "./errors"
require "./names"
require "./name_ideas"
require "./vm"
require "./ip_pool"
require "./capacity"
require "./placement"
require "./images"
require "./systems"
require "./scripts"
require "./created_with"
require "./passwords"
require "./intake"
require "./host_defaults"
require "./locks"
require "./vlans"
require "./limits"
require "./networking"
require "./pending"
require "./cached_images"
require "../private_networks"
require "../ssh_keys"
require "../keys"
require "../firewalls"

module Hotdish
  module VMs
    module Service
      NAME_PATTERN = Names::PATTERN
      MIN_RAM_MB   = 256_i64
      MIN_DISK_GB  =   5_i64
      MAX_VCPUS    =     256
      MAX_NOTES    =  20_000

      record CreateParams,
        name : String,
        host_id : Int64?,
        image_id : Int64?,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        address : String? = nil,
        ssh_key_ids : Array(Int64)? = nil,
        script_ids : Array(Int64) = [] of Int64,
        baseline : Bool = true,
        protected : Bool = true,
        private_network_ids : Array(Int64) = [] of Int64,
        firewall_ids : Array(Int64) = [] of Int64,
        password : String? = nil,
        password_hash : String? = nil,
        ssh_password : Bool = false,
        ip_version : String = "both",
        address6 : String? = nil,
        os : String? = nil,
        extra_ipv4 : Int32 = 0,
        extra_ipv6 : Int32 = 0,
        extra_addresses : Array(String) = [] of String do
        def placement_requirements : Placement::Requirements
          Placement::Requirements.new(vcpus, ram_mb, disk_gb, host_id, address, address6, ip_version, count4, count6)
        end

        def extras4 : Array(String)
          extra_addresses.compact_map { |text| IPv4.parse?(text).try { |value| IPv4.format(value) } }.uniq
        end

        def extras6 : Array(String)
          extra_addresses.compact_map { |text| IPv6.parse?(text).try { |value| IPv6.format(value) } }.uniq
        end

        def count4 : Int32
          {extra_ipv4, extras4.size}.max
        end

        def count6 : Int32
          {extra_ipv6, extras6.size}.max
        end
      end

      IP_VERSIONS = {"both", "ipv4", "ipv6"}

      def self.create_lock : Mutex
        Capacity.lock
      end

      class_property poll_interval : Time::Span = 2.seconds
      class_property shutdown_timeout : Time::Span = 120.seconds
      class_property slow_shutdown_timeout : Time::Span = 15.minutes
      class_property force_off_timeout : Time::Span = 15.seconds
      class_property address_timeout : Time::Span = 60.seconds
      class_property netplan_timeout : Time::Span = 15.seconds

      def self.create(params : CreateParams, actor : Audit::Actor) : {VM, Int64}
        Commands::Create.new(params, actor).call
      end

      def self.start(vm : VM, actor : Audit::Actor) : Nil
        Commands::Power.new.start(vm, actor)
      end

      def self.stop(vm : VM, actor : Audit::Actor) : Nil
        Commands::Power.new.stop(vm, actor)
      end

      def self.force_off(vm : VM, actor : Audit::Actor) : Nil
        Commands::Power.new.force_off(vm, actor)
      end

      def self.reboot(vm : VM, actor : Audit::Actor) : Nil
        Commands::Power.new.reboot(vm, actor)
      end

      def self.set_protected(vm : VM, on : Bool, typed_name : String?, actor : Audit::Actor) : Nil
        Commands::SetProtected.new(vm, on, typed_name, actor).call
      end

      def self.delete(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
        Commands::Remove.new.delete(vm, typed_name, actor)
      end

      def self.cleanup(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
        Commands::Remove.new.cleanup(vm, typed_name, actor)
      end

      def self.update_notes(vm : VM, notes : String, actor : Audit::Actor) : Nil
        Commands::UpdateNotes.new(vm, notes, actor).call
      end

      def self.unique_mac(conn : DB::Connection) : String
        20.times do
          mac = MacAddress.random
          return mac unless MacAddress.taken?(conn, mac)
        end
        raise Error.new("couldn't find an unused MAC address after 20 tries")
      end

      def self.host_for(vm : VM) : Host
        Hosts.get?(vm.host_id) || raise Error.new("#{vm.name}'s host isn't connected right now")
      end

      def self.guarded(vm : VM, actor : Audit::Actor, action : String, details : Hash(String, String) = {} of String => String, ready : Bool = true, & : VM -> T) : T forall T
        held = false
        begin
          ensure_ready!(Repo.find!(vm.id)) if ready
          unless Locks.try_hold(vm.host_id, vm.name)
            raise BusyError.new("#{vm.name} is busy with another job. Try again in a moment")
          end
          held = true
          Jobs.with_vm_lock(vm.host_id, vm.name) do
            current = Repo.find!(vm.id)
            ensure_ready!(current) if ready
            result = yield current
            Audit.record(action, actor, current.name, details)
            result
          end
        ensure
          Locks.release(vm.host_id, vm.name) if held
        end
      rescue error : Error
        Audit.record(action, actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      rescue error : Host::Error
        message = "#{vm.name}: #{error.message}"
        Audit.record(action, actor, vm.name, details.merge({"error" => message}), Audit::Result::Failed)
        raise Error.new(message)
      end

      def self.ensure_ready!(vm : VM) : Nil
        case vm.status
        when "ready"
          return
        when "provisioning"
          raise Error.new("#{vm.name} is still being created")
        when "deleting"
          raise Error.new("#{vm.name} is being deleted")
        when "rescue"
          raise Error.new("#{vm.name} is in rescue mode. Leave rescue mode first")
        else
          raise Error.new("#{vm.name} failed to create. Clean it up or delete it")
        end
      end

      def self.check_turned_on!(image : Image, keep : Int64? = nil) : Nil
        ProvisionSpec.new.check_turned_on!(image, keep)
      end

      def self.check_os_support!(host : Host, image : Image) : Nil
        ProvisionSpec.new.check_os_support!(host, image)
      end

      def self.bridge_for(host : Host) : String
        stored = Hotdish.db.reader.query_one?("SELECT bridge FROM hosts WHERE id = ?", host.id, as: String?)
        stored.try(&.presence) || Settings.string("host.bridge")
      end

      def self.network_spec(bridge : String, mac : String, main : IpPool::Address, ipv6 : IpPool::Address?) : HostTypes::NetworkSpec
        Networking.network_spec(bridge, mac, main, ipv6)
      end

      def self.prepare_ipv6(host : Host, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter) : Nil
        Networking.prepare_ipv6(host, network, reporter)
      end

      def self.enqueue_claimed(kind : String, host : Host, vm_id : Int64, name : String, actor : Audit::Actor, params : Hash(String, String), slots : Array(Int64)? = nil, &block : Jobs::DatabaseReporter -> Nil) : Int64
        Locks.claim(host.id, name)
        begin
          Jobs.enqueue(kind, host_id: host.id, actor: actor, vm_id: vm_id, vm_name: name, params: params, subject: Jobs::Subject.vm(vm_id, name), slots: slots) do |reporter|
            begin
              block.call(reporter)
            ensure
              Locks.release(host.id, name)
            end
          end
        rescue error
          Locks.release(host.id, name)
          raise error
        end
      end

      def self.complete_create(vm_id : Int64, name : String, address_id : Int64?, address : String, actor : Audit::Actor, reporter : Jobs::Reporter, & : -> String) : Nil
        FinishCreate.new(vm_id, name, address_id, address, actor, reporter).call { yield }
      end
    end
  end
end
