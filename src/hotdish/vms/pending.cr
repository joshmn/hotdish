require "json"
require "../host"
require "../hosts"
require "./vm"
require "./disks"

module Hotdish
  module VMs
    module Pending
      STALE_AFTER = 5.minutes

      CPU_LABELS = {
        "host-model"       => "Like the host's CPU (host-model)",
        "host-passthrough" => "Exactly the host's CPU (host-passthrough)",
        "maximum"          => "QEMU's max CPU",
        "default"          => "QEMU's default CPU",
      }

      record Change, key : String, label : String, before : String, after : String do
        include JSON::Serializable
      end

      record State, changes : Array(Change), checked_at : Int64 do
        def waiting? : Bool
          !changes.empty?
        end
      end

      def self.diff(config : HostTypes::VmConfig, disk_names : Hash(String, String) = {} of String => String) : Array(Change)
        running = config.running
        return [] of Change unless running
        saved = config.saved
        rows = [] of Change
        rows << Change.new("vcpus", "vCPUs", running.vcpus.to_s, saved.vcpus.to_s) unless running.vcpus == saved.vcpus
        rows << Change.new("ram_mb", "Memory", ram_text(running.ram_mb), ram_text(saved.ram_mb)) unless running.ram_mb == saved.ram_mb
        unless running.passthrough? == saved.passthrough?
          rows << Change.new("cpu_mode", "CPU model", cpu_label(running), cpu_label(saved))
        end
        rows << Change.new("watchdog", "Restart the VM if it freezes", on_off(running.watchdog), on_off(saved.watchdog)) unless running.watchdog == saved.watchdog
        rows << Change.new("rng", "Random numbers from the host", on_off(running.rng), on_off(saved.rng)) if saved.rng && !running.rng
        rows << Change.new("discard", "Give freed disk space back to the host", on_off(running.discard), on_off(saved.discard)) if saved.discard && !running.discard
        rows << Change.new("return_memory", "Give freed memory back to the host", on_off(running.return_memory), on_off(saved.return_memory)) unless running.return_memory == saved.return_memory
        rows << Change.new("crash_recovery", "Crash recovery", on_off(running.crash_recovery), on_off(saved.crash_recovery)) if saved.crash_recovery && !running.crash_recovery
        unless running.placement.canonical == saved.placement.canonical
          nodes = config.numa_nodes || [] of HostTypes::NumaNode
          rows << Change.new("placement", "CPU placement", placement_label(running, nodes), placement_label(saved, nodes))
        end
        unless running.disks == saved.disks
          rows << Change.new("disks", "Disks", disks_text(running.disks, disk_names), disks_text(saved.disks, disk_names))
        end
        rows
      end

      def self.cpu_label(setup : HostTypes::VmSetup) : String
        mode = setup.cpu_mode
        return CPU_LABELS[mode]? || mode unless mode == "custom"
        model = setup.cpu_model
        return CPU_LABELS["maximum"] if model == "max"
        model ? "Like the host's CPU (host-model, #{model})" : CPU_LABELS["host-model"]
      end

      def self.placement_label(setup : HostTypes::VmSetup, nodes : Array(HostTypes::NumaNode)) : String
        placement = setup.placement
        return "Any CPU on the host" unless placement.pinned?
        if node = setup.numa_node(nodes)
          memory = placement.strict? ? "memory only from node #{node.id}" : "memory from node #{node.id} first"
          return "Node #{node.id}, CPUs #{node.cpus}, #{memory}"
        end
        "Custom: #{custom_parts(setup, nodes).join(", ")}"
      end

      def self.custom_parts(setup : HostTypes::VmSetup, nodes : Array(HostTypes::NumaNode)) : Array(String)
        placement = setup.placement
        return ["placed by numad"] if placement.automatic
        parts = [] of String
        cpus = placement.vcpu_cpus(setup.vcpus)
        if cpus
          inside = nodes.find { |node| cpus.subset_of?(node.cpu_set) }
          parts << "vCPUs on CPUs #{HostTypes::CpuList.format(cpus)}#{inside ? " (node #{inside.id})" : ""}"
        elsif !placement.vcpu_pins.empty?
          parts << "vCPUs pinned one by one"
        elsif cpuset = placement.cpuset
          parts << "vCPUs on CPUs #{cpuset}"
        else
          parts << "vCPUs on any CPU"
        end
        if emulator = placement.emulator_pin
          parts << "QEMU on CPUs #{HostTypes::CpuList.canonical(emulator)}" unless cpus && HostTypes::CpuList.parse(emulator) == cpus
        end
        parts << memory_text(placement)
        parts
      end

      def self.memory_text(placement : HostTypes::CpuPlacement) : String
        nodes = placement.memory_nodes || return "memory from any node"
        list = HostTypes::CpuList.canonical(nodes) || nodes
        noun = HostTypes::CpuList.parse(nodes).try(&.size.==(1)) ? "node" : "nodes"
        case placement.memory_mode
        when "preferred"   then "memory from #{noun} #{list} first"
        when "interleave"  then "memory spread over #{noun} #{list}"
        when "restrictive" then "memory only from #{noun} #{list} (restrictive)"
        else                    "memory only from #{noun} #{list}"
        end
      end

      def self.cpu_mode_label(mode : String) : String
        CPU_LABELS[mode]? || mode
      end

      def self.ram_text(mb : Int64) : String
        mb >= 1024 && mb % 1024 == 0 ? "#{mb // 1024} GB" : "#{mb} MB"
      end

      def self.on_off(value : Bool) : String
        value ? "On" : "Off"
      end

      def self.disks_text(targets : Array(String), names : Hash(String, String)) : String
        return "None" if targets.empty?
        targets.map { |target| names[target]? || target }.join(", ")
      end

      def self.disk_names(vm_id : Int64) : Hash(String, String)
        names = {"vda" => "system disk"}
        Disks.list(vm_id).each do |disk|
          names[disk.target] = disk.name
        end
        names
      end

      def self.refresh(vm : VM) : State?
        return nil unless vm.ready?
        host = Hosts.get?(vm.host_id)
        return nil unless host && host.online?
        config = host.vm_config(vm.name)
        record(vm, config)
      rescue Host::Error
        nil
      end

      def self.record(vm : VM, config : HostTypes::VmConfig) : State
        changes = diff(config, disk_names(vm.id))
        if Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE id = ? AND import_fallback IS NOT NULL", vm.id, as: Int32)
          changes.unshift(Change.new("import", "Setup", "The one it came with", "Hot Dish's, with its console and watchdog"))
        end
        now = Time.utc.to_unix
        before = cached(vm.id)
        Hotdish.db.writer.exec(
          "INSERT INTO vm_pending (vm_id, changes, checked_at) VALUES (?, ?, ?) ON CONFLICT (vm_id) DO UPDATE SET changes = excluded.changes, checked_at = excluded.checked_at",
          vm.id, changes.to_json, now
        )
        Hotdish.db.writer.exec("UPDATE vms SET autostart = ? WHERE id = ? AND autostart != ?", config.autostart ? 1 : 0, vm.id, config.autostart ? 1 : 0)
        state = State.new(changes, now)
        Repo.publish_state(vm.id) unless before.try(&.changes) == changes
        state
      end

      def self.cached(vm_id : Int64) : State?
        row = Hotdish.db.reader.query_one?("SELECT changes, checked_at FROM vm_pending WHERE vm_id = ?", vm_id, as: {String, Int64})
        return nil unless row
        State.new(Array(Change).from_json(row[0]), row[1])
      rescue JSON::ParseException
        nil
      end

      def self.current(vm : VM, now : Time = Time.utc) : State?
        found = cached(vm.id)
        return found if found && now.to_unix - found.checked_at < STALE_AFTER.total_seconds.to_i64
        refresh(vm) || found
      end

      def self.waiting_ids : Set(Int64)
        Hotdish.db.reader.query_all("SELECT vm_id FROM vm_pending WHERE changes != '[]'", as: Int64).to_set
      end

      def self.waiting_on(host_id : Int64) : Array({String, Array(Change)})
        rows = Hotdish.db.reader.query_all("SELECT v.name, p.changes FROM vm_pending p JOIN vms v ON v.id = p.vm_id WHERE v.host_id = ? AND v.status = 'ready' AND p.changes != '[]' ORDER BY v.name", host_id, as: {String, String})
        rows.map { |name, changes| {name, Array(Change).from_json(changes)} }
      rescue JSON::ParseException
        [] of {String, Array(Change)}
      end

      def self.forget(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM vm_pending WHERE vm_id = ?", vm_id)
      end
    end
  end
end
