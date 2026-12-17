require "./move/destinations"
require "./move/preflight"
require "./move/links"
require "./move/summary"
require "./move/start"
require "./move/recovery"

require "../byte_size"
require "./guest_network"
require "json"
require "./service"
require "./moving"
require "./reservations"
require "./netplan"
require "./guest_os"
require "./vlans"
require "./networking"
require "../remote/pki"
require "../backups/chain_reset"

module Hotdish
  module VMs
    module Move
      Log = ::Log.for("move")

      ASSUMED_RATE   = 12_500_000_i64
      SHUTDOWN_GUESS =         30_i64
      PREPARE_GUESS  =         60_i64
      BOOT_GUESS     =         45_i64
      SPARE_BYTES    = 1024_i64 * 1024 * 1024
      GIB            = 1024_i64 * 1024 * 1024
      TAILSCALE      = IPv4::Cidr.parse("100.64.0.0/10")

      class_property issue_keys : Proc(Credentials) = -> { Credentials.issue }
      class_property hosts_changed : Proc(Int64, Nil) = ->(_host_id : Int64) { }
      class_property boot_timeout : Time::Span = 5.minutes
      class_property address_timeout : Time::Span = 2.minutes
      class_property poll_interval : Time::Span = 2.seconds
      class_property connect_seconds : Int32 = 30
      class_property wait_seconds : Int32 = 90
      class_property probe_seconds : Int32 = 3
      class_property receive_grace : Time::Span = 15.minutes

      record Credentials, ca : String, server_cert : String, server_key : String, client_cert : String, client_key : String do
        def self.issue : Credentials
          server = Remote::PKI.issue_pair("hotdish move receiver", true)
          client = Remote::PKI.issue_pair("hotdish move sender", false)
          new(Remote::PKI.ca_pem, server[0], server[1], client[0], client[1])
        end

        def receiver_keys : HostTypes::MoveKeys
          HostTypes::MoveKeys.new(ca, server_cert, server_key, Remote::PKI.fingerprint(client_cert))
        end

        def sender_keys : HostTypes::MoveKeys
          HostTypes::MoveKeys.new(ca, client_cert, client_key, Remote::PKI.fingerprint(server_cert))
        end
      end

      record Destination, id : Int64, name : String, usable : Bool, reason : String?, free_addresses : Int32 do
        include JSON::Serializable
      end

      record PlanDisk, name : String, target : String, files : Int32, bytes : Int64, virtual_bytes : Int64 do
        include JSON::Serializable
      end

      record Plan,
        vm_id : Int64,
        vm_name : String,
        source_id : Int64,
        source_name : String,
        target_id : Int64,
        target_name : String,
        address : String?,
        vlan : Int32?,
        new_mac : String?,
        old_address : String?,
        tailscale_ip : String?,
        links : Array(String),
        via : String?,
        rate : Int64,
        measured : Bool,
        disk_bytes : Int64,
        virtual_bytes : Int64,
        downtime_seconds : Int64,
        downtime_high_seconds : Int64,
        running : Bool,
        protected : Bool,
        private_networks : Array(String),
        firewalls : Array(String),
        problems : Array(String),
        ipv6_block : String? = nil,
        old_ipv6 : String? = nil,
        ipv6_only : Bool = false,
        disks : Array(PlanDisk) = [] of PlanDisk,
        snapshots : Array(String) = [] of String,
        manual_network : Bool = false,
        new_prefix : Int32? = nil,
        new_gateway : String? = nil,
        new_dns : Array(String) = [] of String,
        old_extras : Array(String) = [] of String do
        include JSON::Serializable

        def ready? : Bool
          problems.empty?
        end
      end

      def self.port : Int32
        value = Settings.int("vm.move_port")
        (1..65535).includes?(value) ? value : 8042
      end

      def self.destinations(vm : VM) : Array(Destination)
        Destinations.new.destinations(vm)
      end

      def self.target_problem(vm : VM, host_id : Int64, name : String, arch : String?) : String?
        Destinations.new.target_problem(vm, host_id, name, arch)
      end

      def self.check(vm : VM, host_id : Int64, address : String? = nil, probe : Bool = true) : Plan
        Preflight.new.check(vm, host_id, address, probe)
      end

      def self.supports_disks?(host : Host) : Bool
        Destinations.new.supports_disks?(host)
      end

      def self.disks_update_message(host_name : String) : String
        Destinations.new.disks_update_message(host_name)
      end

      def self.layers_words(data_disks : Array(String), snapshots : Array(String)) : String
        Summary.new.layers_words(data_disks, snapshots)
      end

      def self.source_problems(name : String, disk : HostTypes::MoveSource, data_disks : Array(String)) : Array(String)
        Preflight.new.source_problems(name, disk, data_disks)
      end

      def self.plan_disks(name : String, disk : HostTypes::MoveSource) : Array(PlanDisk)
        Preflight.new.plan_disks(name, disk)
      end

      def self.file_names(host : Host, name : String) : Array(String)?
        Recovery.new.file_names(host, name)
      end

      def self.start(vm : VM, host_id : Int64, address : String?, force_off : Bool, typed_name : String, actor : Audit::Actor, network_by_hand : Bool = false) : Int64
        Start.new(vm, host_id, address, force_off, typed_name, actor, network_by_hand).call
      end

      def self.install_waiting : Nil
        Recovery.new.install_waiting
      end

      def self.resume_waiting(job : Jobs::Job, vm_id : Int64, address_id : Int64, ipv6_id : Int64?, links : Array(String), force_off : Bool, actor : Audit::Actor, reporter : Jobs::DatabaseReporter, extra_ids : Array(Int64) = [] of Int64) : Nil
        Recovery.new.resume_waiting(job, vm_id, address_id, ipv6_id, links, force_off, actor, reporter, extra_ids)
      end

      def self.settle_interrupted(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Bool
        Recovery.new.settle_interrupted(vm, job, reporter)
      end

      def self.settle_leftovers(host_id : Int64? = nil) : Nil
        Recovery.new.settle_leftovers(host_id)
      end

      def self.leftover_message(name : String, source : String, reason : String?) : String
        Summary.new.leftover_message(name, source, reason)
      end

      def self.reach_advice(source : String, target : String) : String
        Summary.new.reach_advice(source, target)
      end

      def self.human_bytes(value : Int) : String
        Summary.new.human_bytes(value)
      end

      def self.rate_words(rate : Int64) : String
        Summary.new.rate_words(rate)
      end

      def self.minutes_words(seconds : Int64) : String
        Summary.new.minutes_words(seconds)
      end

      def self.host_name(host_id : Int64) : String?
        Destinations.new.host_name(host_id)
      end

      def self.arch_of(host_id : Int64) : String?
        Destinations.new.arch_of(host_id)
      end

      def self.online?(host : Host) : Bool
        Destinations.new.online?(host)
      end

      class Gate
        @@gates = {} of Int64 => Gate
        @@mutex = Mutex.new

        def self.for(host_id : Int64) : Gate
          @@mutex.synchronize { @@gates[host_id] ||= new }
        end

        def initialize
          @slot = Channel(Nil).new(1)
        end

        def acquire(reporter : Jobs::Reporter, target : String) : Nil
          announced = false
          loop do
            select
            when @slot.send(nil)
              return
            when timeout(1.second)
              unless announced
                reporter.log("waiting for another move into #{target} to finish")
                announced = true
              end
              reporter.check_cancelled!
            end
          end
        end

        def release : Nil
          select
          when @slot.receive
          else
          end
        end
      end
    end
  end
end

require "./move/runner"
