module Hotdish
  module VMs
    class NumaPlacement
      def numa_change(host : Host, vm : VM, before : HostTypes::VmConfig, node_text : String?, strict : Bool?) : HostTypes::NumaPin?
        wanted = wanted_node(before, node_text, strict) || return
        nodes = before.numa_nodes || raise ValidationError.new("update #{host.name} first, its agent is too old to pin a VM to a NUMA node")
        saved = before.saved
        return saved.placement.pinned? ? HostTypes::NumaPin.new : nil if wanted == "any"
        node = pick_node(host, vm, nodes, wanted)
        only_here = strict.nil? ? saved.placement.strict? : strict
        return if saved.numa_node(nodes).try(&.id) == node.id && saved.placement.strict? == only_here
        check_node_fits!(vm, saved, node, only_here)
        HostTypes::NumaPin.new(node.id, only_here)
      end

      private def wanted_node(before : HostTypes::VmConfig, node_text : String?, strict : Bool?) : String?
        wanted = node_text.try(&.strip.downcase.presence)
        return wanted if wanted
        return if strict.nil?
        saved = before.saved
        current = before.numa_nodes.try { |nodes| saved.numa_node(nodes) } || return
        current.id.to_s if strict != saved.placement.strict?
      end

      private def pick_node(host : Host, vm : VM, nodes : Array(HostTypes::NumaNode), wanted : String) : HostTypes::NumaNode
        id = wanted.to_i? || raise ValidationError.new("the NUMA node has to be any or a node number, like 0")
        raise ValidationError.new("#{host.name} has one NUMA node, so there's nothing to pin #{vm.name} to") if nodes.size < 2
        nodes.find(&.id.==(id)) || raise ValidationError.new("#{host.name} has no NUMA node #{id}. Its nodes are #{nodes.map(&.id).join(", ")}")
      end

      private def check_node_fits!(vm : VM, saved : HostTypes::VmSetup, node : HostTypes::NumaNode, only_here : Bool) : Nil
        if saved.vcpus > node.cpu_count
          raise ValidationError.new("#{vm.name} has #{saved.vcpus} vCPUs and node #{node.id} has #{node.cpu_count} CPUs. Lower its vCPUs first, or leave it on any CPU")
        end
        return unless only_here && node.memory_mb > 0 && saved.ram_mb > node.memory_mb
        raise ValidationError.new("#{vm.name} has #{Pending.ram_text(saved.ram_mb)} of memory and node #{node.id} has #{Pending.ram_text(node.memory_mb)}, so it couldn't start with memory only from that node. Let it use other nodes when this one is full, or lower its memory")
      end
    end
  end
end
