require "json"
require "./records"
require "../params"
require "../../vms/service"
require "../../vms/capacity"
require "../../monitoring/store"

module Hotdish
  module Web
    module Presenters
      module PlacementPresenter
        GIB   = VMs::Capacity::GIB
        STALE = 300_i64

        record Free, vcpus : Int64, ram_mb : Int64, disk_gb : Int64 do
          include JSON::Serializable
        end

        record Shares, vcpu_pct : Float64, ram_pct : Float64, disk_pct : Float64 do
          include JSON::Serializable
        end

        @[JSON::Serializable::Options(emit_nulls: true)]
        record Entry,
          id : Int64,
          name : String,
          fits : Bool,
          selectable : Bool,
          state : String,
          reason : String?,
          summary : String?,
          note : String?,
          free : Free?,
          left : Free?,
          now : Shares?,
          after : Shares?,
          checked_at : Int64?,
          stale : Bool do
          include JSON::Serializable
        end

        @[JSON::Serializable::Options(emit_nulls: true)]
        record Result, hosts : Array(Entry), pick : Int64? do
          include JSON::Serializable

          def entry(id : Int64?) : Entry?
            return unless id
            hosts.find { |host| host.id == id }
          end

          def pick_entry : Entry?
            entry(pick)
          end
        end

        def self.from_fields(fields : Params::Fields, rows : Array(HostRow), now : Int64 = Time.utc.to_unix) : Result
          params = Params.create(fields, Params::PasswordChoice.new)
          pin = params.private_network_ids.first?.try { |id| PrivateNetworks::Repo.find?(id) }.try(&.host_id)
          build(params, rows, pin, now)
        end

        def self.for_form(form : Forms::CreateForm, rows : Array(HostRow), now : Int64 = Time.utc.to_unix) : Result?
          fields = Params::Fields.new
          fields["vcpus"] = form.vcpus
          fields["ram"] = form.ram
          fields["disk"] = form.disk
          fields["ip_version"] = form.ip_version
          fields["extra_ipv4"] = form.extra_ipv4
          fields["extra_ipv6"] = form.extra_ipv6
          form.address.try { |address| fields["address"] = address }
          fields["private_network_ids"] = form.private_network_ids.map(&.to_s)
          from_fields(fields, rows, now)
        rescue VMs::Error | Host::Error
          nil
        end

        def self.build(params : VMs::Service::CreateParams, rows : Array(HostRow), pin : Int64?, now : Int64 = Time.utc.to_unix) : Result
          live = rows.compact_map { |row| Hosts.get?(row.id) }
          sampled = ->(id : Int64) { Monitoring.store.capacity(id).try { |latest| {latest.capacity, latest.at} } }
          placements, pick = VMs::Placement.preview(live, params.placement_requirements, sampled, pin)
          by_id = placements.to_h { |placement| {placement.host.id, placement} }
          pin_name = pin.try { |id| rows.find { |row| row.id == id }.try(&.name) }
          entries = rows.map do |row|
            placement = by_id[row.id]?
            placement ? entry(row, placement, params, pin_name, now) : blocked(row, "offline", "Not connected")
          end
          Result.new(entries, pick)
        end

        private def self.entry(row : HostRow, placement : VMs::Placement::Assessment, params : VMs::Service::CreateParams, pin_name : String?, now : Int64) : Entry
          case placement.state
          when "offline"
            blocked(row, "offline", offline_reason(row, now))
          when "closed"
            blocked(row, "closed", "Not taking new VMs")
          when "pinned"
            blocked(row, "pinned", "The private network you picked is on #{pin_name || "another host"}")
          when "no_address"
            blocked(row, "no_address", address_reason(params))
          when "no_sample"
            Entry.new(row.id, row.name, false, true, "no_sample", "No capacity check yet, so Hot Dish can't say if it fits. Creating still checks the host live", nil, nil, nil, nil, nil, nil, nil, false)
          else
            candidate = placement.candidate
            checked_at = placement.sampled_at
            candidate && checked_at ? measured(row, candidate, checked_at, params, now) : blocked(row, "offline", "Not connected")
          end
        end

        private def self.blocked(row : HostRow, state : String, reason : String) : Entry
          Entry.new(row.id, row.name, false, false, state, reason, nil, nil, nil, nil, nil, nil, nil, false)
        end

        private def self.measured(row : HostRow, candidate : VMs::Placement::Candidate, checked_at : Int64, params : VMs::Service::CreateParams, now : Int64) : Entry
          cap = candidate.capacity
          pending = VMs::Capacity.pending(row.id)
          given_vcpus = (cap.vcpus_allocated + pending.vcpus).to_i64
          given_ram = cap.memory_allocated_mb + pending.ram_mb
          given_disk = cap.disk_allocated_virtual_bytes + pending.disk_gb * GIB
          limit_vcpus = VMs::Capacity.vcpu_limit(cap).to_i64
          limit_ram = VMs::Capacity.ram_limit_mb(cap)
          limit_disk = VMs::Capacity.disk_limit_bytes(cap)
          free = Free.new(
            {limit_vcpus - given_vcpus, 0_i64}.max,
            {limit_ram - given_ram, 0_i64}.max,
            {(limit_disk - given_disk) // GIB, 0_i64}.max
          )
          left = Free.new(
            {free.vcpus - params.vcpus, 0_i64}.max,
            {free.ram_mb - params.ram_mb, 0_i64}.max,
            {free.disk_gb - params.disk_gb, 0_i64}.max
          )
          before = Shares.new(share(given_vcpus, limit_vcpus), share(given_ram, limit_ram), share(given_disk, limit_disk))
          after = Shares.new(
            share(given_vcpus + params.vcpus, limit_vcpus),
            share(given_ram + params.ram_mb, limit_ram),
            share(given_disk + params.disk_gb * GIB, limit_disk)
          )
          stale = now - checked_at > STALE
          note = stale ? "Last checked #{span(now - checked_at)} ago" : nil
          summary = "#{free.vcpus} vCPU, #{Params.size_text(free.ram_mb)} memory, #{disk_text(free.disk_gb)} disk free"
          reason = candidate.fits? ? nil : shortfall(free, params)
          Entry.new(row.id, row.name, candidate.fits?, true, candidate.fits? ? "ok" : "full", reason, summary, note, free, left, before, after, checked_at, stale)
        end

        private def self.shortfall(free : Free, params : VMs::Service::CreateParams) : String
          lacks = [] of String
          lacks << "#{free.vcpus} vCPU free, not enough for #{params.vcpus}" if free.vcpus < params.vcpus
          lacks << "#{Params.size_text(free.ram_mb)} memory free, not enough for #{Params.size_text(params.ram_mb)}" if free.ram_mb < params.ram_mb
          lacks << "#{disk_text(free.disk_gb)} disk free, not enough for #{params.disk_gb} GB" if free.disk_gb < params.disk_gb
          lacks.join(". ")
        end

        private def self.share(given : Int64, limit : Int64) : Float64
          return 100.0 if limit <= 0
          (given * 100.0 / limit).clamp(0.0, 100.0).round(1)
        end

        private def self.address_reason(params : VMs::Service::CreateParams) : String
          if requested = params.address.presence
            "#{requested} isn't in this host's IP pool"
          elsif params.ip_version == "ipv6" || params.count6 > 0
            "No IPv6 block on this host"
          elsif params.count4 > 0
            "Fewer than #{params.count4 + 1} free addresses in its IP pool"
          else
            "No free address in its IP pool"
          end
        end

        private def self.offline_reason(row : HostRow, now : Int64) : String
          seen = row.last_seen_at
          return "Not checked in for #{span(now - seen)}" if seen && row.status == "offline"
          row.status == "online" ? "Not reachable right now" : row.status.tr("_", " ").capitalize
        end

        def self.disk_text(gb : Int64 | Int32) : String
          return "#{gb} GB" if gb < 1024
          "#{(gb / 1024.0).round(1).to_s.chomp(".0")} TB"
        end

        private def self.span(seconds : Int64) : String
          seconds = {seconds, 0_i64}.max
          return "under a minute" if seconds < 60
          return "#{seconds // 60} min" if seconds < 5400
          return "#{seconds // 3600} h" if seconds < 172_800
          "#{seconds // 86_400} days"
        end
      end
    end
  end
end
