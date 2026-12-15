require "../../host"
require "../../vms/pending"

module Hotdish
  module Web
    module Presenters
      class NumaChoice
        record Option, value : String, label : String, selected : Bool

        getter options : Array(Option)
        getter label : String
        getter note : String?
        getter? strict : Bool

        def initialize(@options : Array(Option), @label : String, @note : String?, @strict : Bool)
        end

        def choosable? : Bool
          !options.empty?
        end

        def self.for(config : HostTypes::VmConfig, host_name : String) : NumaChoice
          saved = config.saved
          nodes = config.numa_nodes
          known = nodes || [] of HostTypes::NumaNode
          label = Hotdish::VMs::Pending.placement_label(saved, known)
          current = saved.numa_node(known)
          custom = saved.placement.pinned? && current.nil?
          unless nodes
            return new([] of Option, label, "Update #{host_name} to pin this VM to one CPU socket.", false)
          end
          if nodes.size < 2 && !custom
            return new([] of Option, label, "#{host_name} has one NUMA node, so there's nothing to pin to.", false)
          end
          options = [] of Option
          options << Option.new("", "#{label} (set outside Hot Dish)", true) if custom
          options << Option.new("any", "Any CPU on the host (recommended)", !custom && current.nil?)
          if nodes.size > 1
            nodes.each do |node|
              options << Option.new(node.id.to_s, node_label(node), current.try(&.id) == node.id)
            end
          end
          new(options, label, nil, current ? saved.placement.strict? : false)
        end

        def self.node_label(node : HostTypes::NumaNode) : String
          cpus = node.cpu_count == 1 ? "1 CPU" : "#{node.cpu_count} CPUs"
          memory = node.memory_mb > 0 ? ", #{(node.memory_mb / 1024.0).round.to_i} GB" : ""
          "Node #{node.id}: #{cpus} (#{node.cpus})#{memory}"
        end
      end
    end
  end
end
