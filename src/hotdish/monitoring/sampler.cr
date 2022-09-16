require "../fiber_group"
require "./monitoring"

module Hotdish
  module Monitoring
    module Sampler
      SAMPLE_INTERVAL   = 2.seconds
      AGENT_CONCURRENCY = 4

      class_property stats_timeout : Time::Span = 5.seconds
      class_property agent_timeout : Time::Span = 5.seconds

      @@inflight = Set(Int64).new

      def self.start : Nil
        Monitoring.start
      end

      def self.run_loops : Nil
        Runtime.every(SAMPLE_INTERVAL, "monitoring-sampler") { tick }
        Runtime.every(60.seconds, "monitoring-agents") { check_agents_everywhere }
        Runtime.every(5.minutes, "monitoring-tailscale") { poll_tailscale }
      end

      def self.tick : Nil
        Hosts.all.each do |host|
          next if @@inflight.includes?(host.id)
          @@inflight << host.id
          spawn(name: "monitoring-sample-#{host.id}") do
            begin
              sample(host)
            rescue error
              Log.warn(exception: error) { "couldn't sample host #{host.id}" }
            ensure
              @@inflight.delete(host.id)
            end
          end
        end
      end

      def self.sample(host : Host, now : Int64 = Monitoring.now_unix) : Bool
        return false unless host.online?
        stats_channel = Channel(HostTypes::HostStats?).new(1)
        domains_channel = Channel(Array(HostTypes::DomainStats)?).new(1)
        spawn(name: "monitoring-host-stats-#{host.id}") do
          stats_channel.send(Monitoring.with_timeout(stats_timeout) { host.host_stats })
        end
        spawn(name: "monitoring-domain-stats-#{host.id}") do
          domains_channel.send(Monitoring.with_timeout(stats_timeout) { host.domain_stats })
        end
        stats = stats_channel.receive
        domains = domains_channel.receive
        if stats
          Monitoring.store.record_host(host.id, stats, now)
          Events.publish("host:#{host.id}", "stats", stats)
        end
        if domains
          Monitoring.store.record_domains(host.id, domains, now)
          domains.each { |domain| Events.publish("vm:#{domain.name}", "stats", domain) }
          observe_domains(host.id, domains, now)
        end
        !stats.nil? || !domains.nil?
      end

      def self.observe_domains(host_id : Int64, domains : Array(HostTypes::DomainStats), now : Int64) : Nil
        up = {} of String => Bool
        domains.each { |domain| up[domain.name] = domain.state.up? }
        known_vm_names(host_id).each { |name| up[name] ||= false }
        up.each { |name, is_up| Monitoring.store.observe_vm(host_id, name, is_up, now) }
      end

      def self.known_vm_names(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE host_id = ?", host_id, as: String)
      end

      def self.ready_vm_names(host_id : Int64) : Array(String)
        Hotdish.db.reader.query_all("SELECT name FROM vms WHERE host_id = ? AND status = 'ready'", host_id, as: String)
      end

      def self.check_agents_everywhere : Nil
        Hosts.all.each do |host|
          spawn(name: "monitoring-agents-#{host.id}") do
            check_agents(host)
          rescue error
            Log.warn(exception: error) { "couldn't run the guest agent checks on host #{host.id}" }
          end
        end
      end

      def self.check_agents(host : Host, now : Int64 = Monitoring.now_unix) : Nil
        return unless host.online?
        names = ready_vm_names(host.id)
        running = names.select { |name| Monitoring.store.vm_up?(host.id, name) }
        (names - running).each { |name| Monitoring.store.clear_agent(host.id, name) }
        slots = Channel(Nil).new(AGENT_CONCURRENCY)
        FiberGroup.wait do |group|
          running.each do |name|
            slots.send(nil)
            group.spawn do
              begin
                answered = Monitoring.with_timeout(agent_timeout) { host.agent_ping(name) } || false
                Monitoring.store.observe_agent(host.id, name, answered, now)
              ensure
                slots.receive
              end
            end
          end
        end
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
        Hotdish.db.reader.query_each("SELECT name, tailscale_device_id FROM vms") do |rs|
          name = rs.read(String)
          device_id = rs.read(String?)
          device = (device_id && by_id[device_id]?) || by_hostname[name]?
          Monitoring.store.set_tailscale(name, device.online) if device
        end
      end
    end
  end
end
