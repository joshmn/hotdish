require "wait_group"
require "./monitoring"
require "../vms/iso_agent"
require "../vms/vm"
require "../vms/cached_images"

module Hotdish
  module Monitoring
    module Sampler
      AGENT_CONCURRENCY = 4

      class_property stats_timeout : Time::Span = 5.seconds
      class_property agent_timeout : Time::Span = 5.seconds
      class_property disk_timeout : Time::Span = 30.seconds

      def self.start : Nil
        Monitoring.start
      end

      def self.run_loops : Nil
        Runtime.every(-> { Checkins.sample }, "monitoring-sampler") { tick }
        Runtime.every(60.seconds, "monitoring-agents") { check_agents_everywhere }
        Runtime.every(5.minutes, "monitoring-tailscale") { poll_tailscale }
        Runtime.every(2.minutes, "monitoring-capacity") { sample_capacity_everywhere }
        Runtime.every(5.minutes, "monitoring-images") { sample_images_everywhere }
      end

      def self.sample_images_everywhere : Nil
        Hosts.all.each do |host|
          next unless host.online?
          key = "images:#{host.id}"
          next if Monitoring.in_flight?(key)
          spawn(name: "monitoring-images-#{host.id}") { sample_images(host) }
        end
      end

      def self.sample_images(host : Host) : Array(String)?
        Monitoring.with_timeout(disk_timeout, "images:#{host.id}") { VMs::CachedImages.refresh(host) }
      rescue error
        Log.warn(exception: error) { "couldn't list images on host #{host.id}" }
        nil
      end

      def self.sample_capacity_everywhere : Nil
        Hosts.all.each do |host|
          next unless host.online?
          key = "capacity:#{host.id}"
          next if Monitoring.in_flight?(key)
          spawn(name: "monitoring-capacity-#{host.id}") { sample_capacity(host) }
        end
      end

      def self.sample_capacity(host : Host, now : Int64 = Monitoring.now_unix) : HostTypes::Capacity?
        capacity = Monitoring.with_timeout(disk_timeout, "capacity:#{host.id}") { host.capacity }
        return unless capacity
        Monitoring.store.store_capacity(host.id, capacity, now)
        store_facts(host.id, capacity)
        sample_hardware(host) unless hardware_known?(host.id)
        Events.publish("host:#{host.id}", "capacity", capacity)
        capacity
      rescue error
        Log.warn(exception: error) { "couldn't read capacity on host #{host.id}" }
        nil
      end

      def self.hardware_known?(host_id : Int64) : Bool
        Monitoring.services.hardware_mutex.synchronize { Monitoring.services.hardware_known.includes?(host_id) }
      end

      def self.forget_hardware(host_id : Int64) : Nil
        Monitoring.services.hardware_mutex.synchronize { Monitoring.services.hardware_known.delete(host_id) }
      end

      def self.sample_hardware(host : Host) : HostTypes::Hardware?
        Monitoring.services.hardware_mutex.synchronize { Monitoring.services.hardware_known << host.id }
        hardware = host.hardware
        store_hardware(host.id, hardware) if hardware
        hardware
      rescue error
        forget_hardware(host.id)
        Log.warn(exception: error) { "couldn't read hardware on host #{host.id}" }
        nil
      end

      def self.store_hardware(host_id : Int64, hardware : HostTypes::Hardware) : Nil
        Hotdish.db.writer.exec("UPDATE hosts SET hardware_json = ?, hardware_at = unixepoch() WHERE id = ?", hardware.to_json, host_id)
      end

      def self.store_facts(host_id : Int64, capacity : HostTypes::Capacity) : Nil
        return if capacity.cpu_model.nil? && capacity.os_name.nil? && capacity.kernel_running.nil? && capacity.kernel_installed.nil?
        Hotdish.db.writer.exec(
          "UPDATE hosts SET cpu_model = COALESCE(?, cpu_model), os_name = COALESCE(?, os_name), kernel_running = COALESCE(?, kernel_running), kernel_installed = COALESCE(?, kernel_installed) WHERE id = ?",
          capacity.cpu_model, capacity.os_name, capacity.kernel_running, capacity.kernel_installed, host_id)
      end

      def self.tick : Nil
        Hosts.all.each do |host|
          next if Monitoring.services.sampling.includes?(host.id)
          Monitoring.services.sampling << host.id
          spawn(name: "monitoring-sample-#{host.id}") do
            begin
              sample(host)
            rescue error
              Log.warn(exception: error) { "couldn't sample host #{host.id}" }
            ensure
              Monitoring.services.sampling.delete(host.id)
            end
          end
        end
      end

      def self.sample(host : Host, now : Int64 = Monitoring.now_unix) : Bool
        return false unless host.online?
        stats_channel = Channel(HostTypes::HostStats?).new(1)
        domains_channel = Channel(Array(HostTypes::DomainStats)?).new(1)
        spawn(name: "monitoring-host-stats-#{host.id}") do
          stats_channel.send(Monitoring.with_timeout(stats_timeout, "host_stats:#{host.id}") { host.host_stats })
        end
        spawn(name: "monitoring-domain-stats-#{host.id}") do
          domains_channel.send(Monitoring.with_timeout(stats_timeout, "domain_stats:#{host.id}") { host.domain_stats })
        end
        stats = stats_channel.receive
        domains = domains_channel.receive
        stats = nil unless finite_host?(stats)
        domains = domains.try(&.select { |domain| finite_domain?(domain) })
        if stats
          Monitoring.store.record_host(host.id, stats, now)
          Events.publish("host:#{host.id}", "stats", stats)
        end
        if domains
          Monitoring.store.record_domains(host.id, domains, now)
          domains.each { |domain| Events.publish("vm:#{domain.name}", "stats", domain) }
          observe_domains(host.id, domains, now)
          Crashes.observe(host.id, domains)
        end
        !stats.nil? || !domains.nil?
      end

      def self.finite_host?(stats : HostTypes::HostStats?) : Bool
        return true unless stats
        Monitoring.finite?(stats.cpu_percent, stats.load1, stats.load5, stats.load15) && stats.temperatures.all? { |sensor| sensor.celsius.finite? }
      end

      def self.finite_domain?(domain : HostTypes::DomainStats) : Bool
        domain.cpu_percent.finite?
      end

      def self.observe_domains(host_id : Int64, domains : Array(HostTypes::DomainStats), now : Int64) : Nil
        up = {} of String => Bool
        domains.each { |domain| up[domain.name] = domain.state.up? }
        known_vm_names(host_id).each { |name| up[name] ||= false }
        up.each do |name, is_up|
          VMs::Repo.state_changed(host_id, name, now) if Monitoring.store.observe_vm(host_id, name, is_up, now)
        end
        Monitoring.store.retain_vms(host_id, up.keys.to_set)
      end

      def self.known_vm_names(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE host_id = ?", host_id, as: String)
      end

      def self.ready_vm_names(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE host_id = ? AND status = 'ready'", host_id, as: String)
      end

      def self.check_agents_everywhere : Nil
        Hosts.all.each do |host|
          next if Monitoring.services.checking_agents.includes?(host.id)
          Monitoring.services.checking_agents << host.id
          spawn(name: "monitoring-agents-#{host.id}") do
            begin
              check_agents(host)
            rescue error
              Log.warn(exception: error) { "couldn't run the guest agent checks on host #{host.id}" }
            ensure
              Monitoring.services.checking_agents.delete(host.id)
            end
          end
        end
      end

      def self.check_agents(host : Host, now : Int64 = Monitoring.now_unix) : Nil
        return unless host.online?
        return unless Monitoring.store.domains_sampled?(host.id)
        names = ready_vm_names(host.id)
        running = names.select { |name| Monitoring.store.vm_up?(host.id, name) }
        awaiting = VMs::IsoAgent.pending_names(host.id)
        (names - running).each { |name| Monitoring.store.clear_agent(host.id, name) }
        slots = Channel(Nil).new(AGENT_CONCURRENCY)
        WaitGroup.wait do |group|
          group.spawn { sample_host_disks(host, now) }
          running.each do |name|
            key = "ping:#{host.id}:#{name}"
            next if Monitoring.in_flight?(key)
            slots.send(nil)
            group.spawn do
              begin
                answered = Monitoring.with_timeout(agent_timeout, key) { host.agent_ping(name) } || false
                Monitoring.store.observe_agent(host.id, name, answered, now)
                sample_guest_disks(host, name, now) if answered
                VMs::IsoAgent.answered(host.id, name) if answered && awaiting.includes?(name)
              ensure
                slots.receive
              end
            end
          end
        end
      end

      def self.sample_host_disks(host : Host, now : Int64) : Nil
        usage = Monitoring.with_timeout(disk_timeout, "disks:#{host.id}") { host.vm_disk_usage }
        Monitoring.store.store_host_disks(host.id, usage, now) if usage
      end

      def self.sample_guest_disks(host : Host, name : String, now : Int64) : Nil
        found = Monitoring.with_timeout(agent_timeout, "fs:#{host.id}:#{name}") { {host.guest_filesystems(name)} }
        Monitoring.store.store_guest_disks(host.id, name, found[0], now) if found
      end

      def self.poll_tailscale : Nil
        client = Tailscale.client?
        return unless client
        devices = Monitoring.with_timeout(20.seconds) { client.devices }
        return unless devices
        apply_tailscale(devices)
      end

      def self.apply_tailscale(devices : Array(Tailscale::Device)) : Nil
        by_id = devices.to_h { |device| {device.id, device} }
        by_hostname = devices.to_h { |device| {device.hostname, device} }
        names = Set(String).new
        Hotdish.db.reader.query_each("SELECT name, tailscale_device_id FROM vms") do |rs|
          name = rs.read(String)
          names << name
          device_id = rs.read(String?)
          device = (device_id && by_id[device_id]?) || by_hostname[name]?
          Monitoring.store.set_tailscale(name, device.online) if device
        end
        Monitoring.store.retain_tailscale(names)
      end
    end
  end
end
