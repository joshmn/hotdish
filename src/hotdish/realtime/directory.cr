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
      Recordings.start_pruning
    end

    module Directory
      @@consoles : ConsoleTails? = nil
      @@spawner : Terminal::Spawner? = nil

      def self.target(name : String) : Target
        vm = VMs::Repo.find_by_name?(name) || raise NotFound.new("no VM named #{name}")
        host = Hosts.get?(vm.host_id) || raise NotFound.new("the host for #{name} isn't connected")
        Target.new(vm.name, host, vm.tailscale_ip, username_for(vm))
      end

      def self.target?(name : String) : Target?
        target(name)
      rescue NotFound
        nil
      end

      def self.username_for(vm : VMs::VM) : String
        image = vm.image_id.try { |id| VMs::Images.find?(id) }
        from_image = image.try { |found| VMs::Images.to_spec(found).username }
        from_image.presence || Settings.string("vm.username")
      end

      def self.console_reader(name : String) : ConsoleTail::Reader
        target = self.target(name)
        host = target.host
        vm_name = target.vm_name
        ->(offset : Int64) { host.console_read(vm_name, offset) }
      end

      def self.consoles : ConsoleTails
        @@consoles ||= ConsoleTails.new(->(name : String) { console_reader(name) })
      end

      def self.spawner : Terminal::Spawner
        @@spawner ||= Terminal::DefaultSpawner.new(Keys.ssh_private_key_path, Keys.known_hosts_path)
      end

      def self.vnc_opener(target : Target) : Vnc::Opener
        host = target.host
        vm_name = target.vm_name
        ->{ host.open_vnc(vm_name) }
      end
    end
  end
end
