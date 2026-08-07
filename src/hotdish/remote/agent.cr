require "./remote"
require "./protocol"
require "./transport"
require "./agent_config"
require "./agent/link"
require "./agent/enroller"
require "./agent/event_store"
require "./agent/reporter"
require "./agent/metrics"
require "./agent/connector"
require "./agent/notifier"
require "./agent/watch"
require "./agent/dispatcher"
require "./agent/stream_pump"
require "./agent/upgrade"
require "./agent/client"
require "../backups/agent_scheduler"

module Hotdish
  module Remote
    module Agent
      @@client : Client? = nil
      @@configs : ConfigStore? = nil

      def self.config : AgentConfig?
        @@configs.try(&.load)
      end

      def self.client : Client?
        @@client
      end

      def self.running? : Bool
        !@@client.nil?
      end

      def self.emit_alert(op : String, rule_key : String, subject : String, message : String = "") : Nil
        @@client.try(&.emit("alert", Protocol::AlertEvent.new(op, rule_key, subject, message)))
      end

      def self.emit_audit(action : String, actor : String, target : String? = nil, details : Hash(String, String) = {} of String => String, result : String = "ok") : Nil
        @@client.try(&.emit("audit", Protocol::AuditEvent.new(action, actor, target, details, result)))
      end

      def self.job_reporter(kind : String, vm_name : String? = nil) : JobReporter
        client = @@client || raise Error.new("the agent isn't running on this machine")
        JobReporter.new(nil, kind, vm_name, ->(_event : Protocol::JobEvent) { }, ->(event : Protocol::JobEvent) { client.emit("job", event); nil })
      end

      def self.open_database : Database
        Hotdish.agent_db? || begin
          Dir.mkdir_p(File.dirname(Paths.agent_database))
          database = Database.new(Paths.agent_database)
          database.migrate!(AGENT_MIGRATIONS)
          Hotdish.agent_db = database
          database
        end
      end

      def self.build(host : Host, link : Link, database : Database, box : SecretBox, connector : Connector, notifier : Notifier = ChannelNotifier.new) : Client
        events = EventStore.new(database)
        commands = CommandStore.new(database)
        configs = ConfigStore.new(database, box)
        watch = Watch.new(database, configs, link, notifier)
        client = Client.new(host, link, events, commands, configs, watch, connector)
        watch.emit_alert = ->(event : Protocol::AlertEvent) { client.emit("alert", event); nil }
        client.dispatcher.upgrade = ->(version : String) { schedule_upgrade(version) }
        client.dispatcher.repoint = ->(url : String) { repoint(url) }
        @@configs = configs
        client
      end

      @@connector : TLSConnector? = nil
      @@configured_url : String? = nil

      def self.release_source : Upgrade::Source
        if connector = @@connector
          Upgrade::PanelSource.new(connector.current_url, connector.context)
        else
          Upgrade::GitHubSource.from_etc
        end
      end

      def self.connector=(value : TLSConnector?) : Nil
        @@connector = value
      end

      def self.repoint(text : String, connector : TLSConnector? = @@connector, configured : String? = @@configured_url) : Link
        url = Remote.public_url_for(text)
        link = Files.load_link || raise Error.new("this host isn't enrolled with a panel yet")
        updated = link.repoint(url, connector.try(&.current_url))
        Files.save_link(updated)
        connector.try { |live| live.urls = updated.dial_urls(configured) }
        fallback = updated.fallback_urls
        Log.info { fallback.empty? ? "the panel moved, dialing #{url} from now on" : "the panel moved, dialing #{url} from now on, then #{fallback.join(", ")} if that fails" }
        updated
      end

      UPGRADE_BUSY = Protocol::UPGRADE_BUSY

      @@upgrading = Atomic(Bool).new(false)

      def self.upgrading? : Bool
        @@upgrading.get
      end

      def self.schedule_upgrade(version : String, source : Upgrade::Source? = nil) : Nil
        _, claimed = @@upgrading.compare_and_set(false, true)
        raise Error.new(UPGRADE_BUSY) unless claimed
        handed_off = false
        begin
          staged = begin
            Upgrade.stage(version, source || release_source)
          rescue error : Error
            raise error if source || !File.exists?(File.join(Paths.etc, "github-token"))
            Log.warn { "couldn't get #{version} from the panel (#{error.message}), trying github" }
            Upgrade.stage(version, Upgrade::GitHubSource.from_etc)
          end
          spawn(name: "remote-agent-upgrade") do
            sleep 1.second
            begin
              Upgrade.install(staged)
            rescue error
              Log.error { "upgrade to #{version} didn't finish: #{error.message}" }
              emit_audit("upgrade.failed", "agent", nil, {"version" => version, "error" => (error.message || "unknown")[0, 400]}, "failed")
            ensure
              @@upgrading.set(false)
            end
          end
          handed_off = true
        ensure
          @@upgrading.set(false) unless handed_off
        end
      end

      def self.run(config : Hotdish::Config) : Nil
        link = Files.load_link
        raise Error.new("this host isn't enrolled with a panel yet. run hotdish agent enroll first") unless link && Files.enrolled?
        Dir.mkdir_p(Files.dir)
        SecretBox.generate_key(Files.secret)
        box = SecretBox.load(Files.secret)
        database = open_database
        host = Hotdish::LocalHost.new(link.host_id, link.host_name)
        host.crash_watch.start if host.responds_to?(:crash_watch)
        urls = link.dial_urls(config.panel_url)
        connector = TLSConnector.new(urls)
        @@connector = connector
        @@configured_url = config.panel_url
        client = build(host, link, database, box, connector)
        @@client = client
        client.commands.interrupt_pending
        sampler = Sampler.new(host, ->(sample : Protocol::MetricLive) { client.emit_live("metric", sample) }, ->(minute : Protocol::MetricMinute) { client.emit("metric", minute); nil }, ->(stats : HostTypes::HostStats) { client.watch.evaluate(stats) }, -> { client.sample_interval })
        sampler.start
        Backups::AgentScheduler.start(database, client)
        Runtime.every(5.seconds, "remote-agent-watch") { client.watch.tick }
        Runtime.every(1.hour, "remote-agent-retention") do
          client.events.purge
          client.commands.purge
        end
        Log.info { "agent for #{link.host_name} is up, dialing #{urls.join(", then ")}" }
        client.run
      ensure
        @@client = nil
      end
    end
  end
end
