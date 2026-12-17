require "../hosts"
require "../settings"
require "./realtime"
require "./backend"
require "./console_tail"
require "./terminal"
require "./vnc"
require "./recordings"

module Hotdish
  module Realtime
    class NotFound < Error
    end

    def self.start : Nil
      return if Hotdish.application.realtime.started.swap(true)
      Recordings.close_orphans
      Recordings.start_pruning
    end

    module Directory
      def self.target(name : String) : Target
        vm = VMs::Repo.find_by_name?(name) || raise NotFound.new("no VM named #{name}")
        host = Hosts.get?(vm.host_id) || raise NotFound.new("the host for #{name} isn't connected")
        Target.new(vm.name, host, vm.tailscale_ip, vm.username.presence || Settings.string("vm.username"), vm.uuid)
      end

      def self.target?(name : String) : Target?
        target(name)
      rescue NotFound
        nil
      end

      def self.console_reader(name : String) : ConsoleTail::Reader
        target = self.target(name)
        host = target.host
        vm_name = target.vm_name
        ->(offset : Int64) { host.console_read(vm_name, offset) }
      end

      def self.consoles : ConsoleTails
        Hotdish.application.realtime.consoles
      end

      def self.spawner : Terminal::Spawner
        Hotdish.application.realtime.spawner
      end

      def self.vnc_opener(target : Target) : Vnc::Opener
        host = target.host
        vm_name = target.vm_name
        -> { host.open_vnc(vm_name) }
      end
    end
  end
end
