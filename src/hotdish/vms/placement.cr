require "../host"
require "./capacity"
require "./intake"
require "./ip_pool"

module Hotdish
  module VMs
    module Placement
      record Requirements,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        host_id : Int64? = nil,
        address : String? = nil,
        address6 : String? = nil,
        ip_version : String = "both",
        count4 : Int32 = 0,
        count6 : Int32 = 0

      record Candidate, host : Host, free_ram_mb : Int64, reasons : Array(String), capacity : HostTypes::Capacity do
        def fits? : Bool
          reasons.empty?
        end
      end

      alias CapacitySource = Proc(Host, HostTypes::Capacity?)

      record Assessment, host : Host, state : String, candidate : Candidate?, sampled_at : Int64? do
        def fits? : Bool
          candidate.try(&.fits?) || false
        end
      end

      LIVE_CAPACITY = ->(host : Host) { host.capacity.as(HostTypes::Capacity?) }

      def self.select!(hosts : Array(Host), params : Requirements) : Host
        if host_id = params.host_id
          host = hosts.find { |candidate| candidate.id == host_id } || raise ValidationError.new("host #{host_id} isn't connected")
          Intake.check!(host.id, host.name)
          reasons = Capacity.check(host, params.vcpus, params.ram_mb, params.disk_gb)
          raise CapacityError.new(reasons) unless reasons.empty?
          return host
        end

        online = hosts.sort_by(&.id).select { |host| online?(host) }
        raise ValidationError.new("no host is online to create the VM on") if online.empty?
        closed = Intake.closed_ids
        open = online.reject { |host| closed.includes?(host.id) }
        if open.empty?
          raise ValidationError.new(Intake.message(online.first.name)) if online.size == 1
          raise ValidationError.new("none of the online hosts are taking new VMs. Turn on Accept new VMs on a host's Settings tab")
        end
        addressable = open.select { |host| address_available?(host, params) }
        if addressable.empty?
          if requested = params.address.presence
            if owner = online.find { |host| closed.includes?(host.id) && address_available?(host, requested) }
              raise ValidationError.new(Intake.message(owner.name))
            end
            raise ValidationError.new("#{requested} isn't in any online host's IP pool")
          end
          if params.ip_version == "ipv6" || params.count6 > 0
            raise PoolEmptyError.new("none of the online hosts has an IPv6 block. Add the block your provider gave you on the Network page")
          end
          if params.count4 > 0
            raise PoolEmptyError.new("no online host has #{params.count4 + 1} free addresses in its IP pool for the main address and #{params.count4} extra. Add a subnet or free some up on the Network page")
          end
          raise PoolEmptyError.new("no online host has a free address in its IP pool. Add a subnet or free one up on the Network page")
        end

        candidates = rank(addressable, params)
        raise ValidationError.new("no host is online to create the VM on") if candidates.empty?
        best = candidates.first
        unless best.fits?
          reasons = candidates.flat_map do |candidate|
            candidates.size == 1 ? candidate.reasons : candidate.reasons.map { |reason| "#{candidate.host.name}: #{reason}" }
          end
          raise CapacityError.new(reasons)
        end
        best.host
      end

      def self.rank(hosts : Array(Host), params : Requirements, capacity : CapacitySource = LIVE_CAPACITY) : Array(Candidate)
        candidates = hosts.compact_map { |host| candidate_for(host, params, capacity) }
        candidates.each_with_index.to_a.sort_by do |(candidate, index)|
          candidate.fits? ? {0, -candidate.free_ram_mb, index} : {1, 0_i64, index}
        end.map(&.first)
      end

      def self.preview(hosts : Array(Host), params : Requirements, sampled : Proc(Int64, {HostTypes::Capacity, Int64}?), pin : Int64? = nil) : {Array(Assessment), Int64?}
        closed = Intake.closed_ids
        states = {} of Int64 => String
        samples = {} of Int64 => {HostTypes::Capacity, Int64}
        eligible = [] of Host
        hosts.sort_by(&.id).each do |host|
          states[host.id] = if !online?(host)
                              "offline"
                            elsif closed.includes?(host.id)
                              "closed"
                            elsif pin && host.id != pin
                              "pinned"
                            elsif !address_available?(host, params)
                              "no_address"
                            elsif sample = sampled.call(host.id)
                              samples[host.id] = sample
                              eligible << host
                              "ok"
                            else
                              "no_sample"
                            end
        end
        cached = ->(host : Host) { samples[host.id]?.try(&.[0]).as(HostTypes::Capacity?) }
        ranked = rank(eligible, params, cached)
        by_id = ranked.to_h { |candidate| {candidate.host.id, candidate} }
        placements = hosts.sort_by(&.id).map do |host|
          Assessment.new(host, states[host.id], by_id[host.id]?, samples[host.id]?.try(&.[1]))
        end
        {placements, ranked.first?.try { |candidate| candidate.fits? ? candidate.host.id : nil }}
      end

      private def self.online?(host : Host) : Bool
        host.online?
      rescue Host::Error
        false
      end

      def self.ipv6_note(host : Host, params : Requirements) : String?
        return nil if params.ip_version == "ipv4"
        return nil unless IpPool.ipv6_block?(host.id)
        return nil if host.ipv6?
        raise ValidationError.new(host.ipv6_update_message) if params.ip_version == "ipv6" || params.address6.presence || params.count6 > 0
        "#{host.name} has an IPv6 block but its agent is too old for IPv6, so this VM gets IPv4 only. Update the agent to give VMs IPv6"
      end

      private def self.address_available?(host : Host, params : Requirements) : Bool
        return false if params.count6 > 0 && !IpPool.ipv6_block?(host.id)
        if params.ip_version == "ipv6"
          return IpPool.ipv6_block?(host.id)
        end
        return false unless address_available?(host, params.address)
        return true if params.count4 == 0
        IpPool.free_count(host.id) >= params.count4 + 1
      end

      private def self.address_available?(host : Host, address : String?) : Bool
        if requested = address.presence
          found = IpPool.find_address?(host.id, requested)
          !found.nil? && found.free?
        else
          IpPool.free_count(host.id) > 0
        end
      end

      private def self.candidate_for(host : Host, params : Requirements, source : CapacitySource) : Candidate?
        queued = Capacity.pending(host.id, source == LIVE_CAPACITY ? host : nil)
        cap = source.call(host) || return
        free = Capacity.free_ram_mb(cap) - queued.ram_mb
        Candidate.new(host, free, Capacity.evaluate(cap, params.vcpus, params.ram_mb, params.disk_gb, queued: queued), cap)
      rescue Host::Error
        nil
      end
    end
  end
end
