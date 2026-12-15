require "json"

module Hotdish
  module HostTypes
    module CpuList
      LIMIT = 65_536

      def self.parse(text : String?) : Set(Int32)?
        return unless text
        cpus = Set(Int32).new
        excluded = Set(Int32).new
        parts = text.strip.split(',').map(&.strip)
        return if parts.empty? || parts.any?(&.empty?)
        parts.each do |part|
          negated = part.starts_with?('^')
          range = range(negated ? part[1..] : part) || return
          return if negated && range.size != 1
          (negated ? excluded : cpus).concat(range)
        end
        result = cpus - excluded
        result.empty? ? nil : result
      end

      def self.format(cpus : Enumerable(Int32)) : String
        sorted = cpus.to_a.uniq!.sort!
        runs = [] of String
        index = 0
        while index < sorted.size
          first = sorted[index]
          last = first
          while index + 1 < sorted.size && sorted[index + 1] == last + 1
            index += 1
            last = sorted[index]
          end
          runs << (first == last ? first.to_s : "#{first}-#{last}")
          index += 1
        end
        runs.join(',')
      end

      def self.canonical(text : String?) : String?
        parse(text).try { |cpus| format(cpus) } || text.try(&.strip.presence)
      end

      private def self.range(text : String) : Range(Int32, Int32)?
        low, dash, high = text.partition('-')
        first = number(low) || return
        last = dash.empty? ? first : (number(high) || return)
        return if last < first || last - first >= LIMIT
        first..last
      end

      private def self.number(text : String) : Int32?
        return unless text.matches?(/\A\d{1,5}\z/)
        text.to_i
      end
    end

    record NumaNode, id : Int32, cpus : String, memory_mb : Int64 = 0_i64 do
      include JSON::Serializable

      def cpu_set : Set(Int32)
        CpuList.parse(cpus) || Set(Int32).new
      end

      def cpu_count : Int32
        cpu_set.size
      end
    end

    record NumaPin, node : Int32? = nil, strict : Bool = false do
      include JSON::Serializable

      def anywhere? : Bool
        node.nil?
      end
    end

    record VcpuPin, vcpu : Int32, cpus : String do
      include JSON::Serializable
    end

    MEMORY_MODES = {"strict", "preferred", "interleave", "restrictive"}

    record CpuPlacement,
      cpuset : String? = nil,
      vcpu_pins : Array(VcpuPin) = [] of VcpuPin,
      emulator_pin : String? = nil,
      memory_mode : String? = nil,
      memory_nodes : String? = nil,
      automatic : Bool = false do
      include JSON::Serializable

      def pinned? : Bool
        automatic || !cpuset.nil? || !vcpu_pins.empty? || !emulator_pin.nil? || !memory_nodes.nil?
      end

      def strict? : Bool
        memory_mode == "strict"
      end

      def canonical : CpuPlacement
        return CpuPlacement.new(automatic: true) if automatic
        CpuPlacement.new(
          cpuset: CpuList.canonical(cpuset),
          vcpu_pins: vcpu_pins.map { |pin| VcpuPin.new(pin.vcpu, CpuList.canonical(pin.cpus) || pin.cpus) }.sort_by!(&.vcpu),
          emulator_pin: CpuList.canonical(emulator_pin),
          memory_mode: memory_nodes ? (memory_mode || "strict") : nil,
          memory_nodes: CpuList.canonical(memory_nodes)
        )
      end

      def vcpu_cpus(vcpus : Int32) : Set(Int32)?
        return if automatic
        base = CpuList.parse(cpuset)
        sets = vcpu_pins.map { |pin| CpuList.parse(pin.cpus) || return }
        if base
          return base if sets.all? { |set| set == base }
          return
        end
        return if sets.empty?
        covered = vcpu_pins.map(&.vcpu).to_set
        return unless (0...Math.max(vcpus, 1)).all? { |vcpu| covered.includes?(vcpu) }
        first = sets.first
        sets.all? { |set| set == first } ? first : nil
      end

      def node(nodes : Array(NumaNode), vcpus : Int32) : NumaNode?
        cpus = vcpu_cpus(vcpus) || return
        memory = CpuList.parse(memory_nodes) || return
        nodes.find do |candidate|
          wanted = candidate.cpu_set
          next false unless wanted == cpus && memory == Set{candidate.id}
          emulator = emulator_pin
          emulator.nil? || CpuList.parse(emulator) == wanted
        end
      end
    end
  end
end
