require "./converge"
require "./core"
require "./doctor"
require "./host_hardening"
require "./vms/restarts"
require "./remote/panel_move"

module Hotdish
  module Server
    Log = ::Log.for("server")

    SHUTDOWN_GRACE = 30.seconds

    @@shutdown_lock = Mutex.new
    @@shutdown_done = false

    def self.controller?(role : Role) : Bool
      role.all? || role == Role::Controller
    end

    def self.host?(role : Role) : Bool
      role.all? || role == Role::Agent
    end

    def self.start(config : Config) : Nil
      level = ENV["HOTDISH_LOG_LEVEL"]?.try { |name| ::Log::Severity.parse?(name) } || ::Log::Severity::Info
      Hotdish.setup_logging(level)
      apply_environment(config)
      role = config.role
      Log.info { "starting hotdish #{VERSION} as #{role.to_s.downcase}" }
      make_directories(role)
      install_signal_handlers(role)
      if role == Role::Agent
        start_agent(config)
      else
        start_controller(config)
      end
      shutdown(role)
    end

    def self.apply_environment(config : Config) : Nil
      ENV["HOTDISH_LISTEN"]?.try { |value| config.listen = value unless value.empty? }
      ENV["HOTDISH_PORT"]?.try(&.to_i?).try { |value| config.port = value }
      ENV["HOTDISH_ROLE"]?.try { |value| Role.from_name?(value).try { |role| config.role = role } }
    end

    def self.make_directories(role : Role) : Nil
      modes = {Paths.keys => 0o700, Paths.agent_keys => 0o700, Paths.disks => 0o711, Paths.images => 0o711, Paths.seeds => 0o711, Paths.scratch => 0o711}
      dirs = [] of String
      dirs.concat(Paths.controller_dirs) if controller?(role)
      dirs.concat(Paths.host_dirs) if host?(role)
      dirs.each do |dir|
        existed = Dir.exists?(dir)
        Dir.mkdir_p(dir, modes[dir]? || 0o750)
        File.chmod(dir, modes[dir]) if (!existed || dir == Paths.scratch) && modes[dir]?
      end
    end

    def self.open_controller_database(migrate : Bool = true) : Nil
      Dir.mkdir_p(Paths.controller, 0o750)
      Hotdish.db = Database.new(Paths.database)
      Hotdish.db.migrate!(CONTROLLER_MIGRATIONS) if migrate
      Hotdish.secret_box = SecretBox.load if File.exists?(Paths.secret_key)
    end

    def self.open_databases_for_doctor(config : Config) : Nil
      if controller?(config.role) && Hotdish.db?.nil? && File.exists?(Paths.database)
        Hotdish.db = Database.new(Paths.database)
        Hotdish.secret_box = SecretBox.load if File.exists?(Paths.secret_key)
      end
      if config.role == Role::Agent && Hotdish.agent_db?.nil? && File.exists?(Paths.agent_database)
        Hotdish.agent_db = Database.new(Paths.agent_database)
      end
    end

    def self.start_controller(config : Config) : Nil
      role = config.role
      Hotdish.db = Database.new(Paths.database)
      Hotdish.db.migrate!(CONTROLLER_MIGRATIONS)
      SecretBox.generate_key(Paths.secret_key)
      Hotdish.secret_box = SecretBox.load
      Keys.ensure!
      Remote.panel_role = role
      Remote::PanelMove.adopt_on_boot
      if moved = Remote::PanelMove.moved_to
        Log.info { "this panel moved to #{moved}, serving only the moved page" }
        Web::App.setup(config)
        Web::App.run
        return
      end
      register_local_host(config) if role.all?
      converge_local(config)
      install_resumers
      Remote::Hooks.host_connected = ->(host_id : Int64) { HostHardening.on_connect(host_id) }
      VMs::Move.hosts_changed = ->(host_id : Int64) { Remote::Controller.push_config(host_id) }
      spawn(name: "hardening-local") { HostHardening.refresh_quietly(1_i64) } if role.all?
      Remote::Reattach.adopt_on_boot
      VMs::Reconciler.run_on_boot
      Monitoring::Sampler.start
      Backups::Scheduler.start
      Jobs::Slots.resume_on_boot
      Snapshots::Scheduler.start
      VMs::Restarts.start
      VMs::ImageRefresher.start
      VMs::Drift.start
      VMs::Reservations.start
      Realtime.start
      Auth.start
      start_doctor(config)
      Remote::Controller.start
      Tailscale::PanelNode.start(config.listen, config.port)
      Web::App.setup(config)
      Log.info { "listening on #{config.listen}:#{config.port}" }
      Web::App.run
    end

    def self.start_agent(config : Config) : Nil
      Hotdish.agent_db = Database.new(Paths.agent_database)
      Hotdish.agent_db.migrate!(AGENT_MIGRATIONS)
      spawn(name: "converge") { Converge.run_once }
      begin
        Remote::Agent.run(config)
      rescue error : Remote::Error
        Log.error { error.message.to_s }
        STDERR.puts error.message
        STDERR.puts "run hotdish agent enroll <token> --panel <url> first" if error.message.to_s.includes?("enroll")
        Runtime.stop!
        Hotdish.agent_db?.try(&.close)
        exit 1
      end
    end

    def self.install_resumers : Nil
      Jobs::Resume.fallback = ->(job : Jobs::Job) { VMs::Reconciler.reconcile_job(job) }
      VMs::Service.install_resumers
      Backups::Resumers.install
      VMs::Move.install_waiting
      VMs::HostImages.install_waiting
      Isos.install_waiting
      Remote::Controller.install_resumers
    end

    def self.converge_local(config : Config) : Bool
      return false unless config.role.all? && config.host_driver == "local"
      spawn(name: "converge") { Converge.run_once(keep_tailscale_ssh: true) }
      true
    end

    def self.register_local_host(config : Config) : Nil
      host = config.host_driver == "fake" ? FakeHost.new(1_i64, "local") : LocalHost.new(1_i64, "local")
      Hosts.register(host)
      host.crash_watch.start if host.is_a?(LocalHost)
    end

    def self.start_doctor(config : Config) : Nil
      spawn(name: "doctor-start") do
        sleep 90.seconds
        Runtime.every(1.hour, "doctor") { Doctor.alert_pass(config) } unless Runtime.stopping?
      end
    end

    def self.install_signal_handlers(role : Role) : Nil
      Process.on_terminate { |_reason| spawn(name: "shutdown") { shutdown(role) } }
    end

    def self.shutdown(role : Role) : Nil
      @@shutdown_lock.synchronize do
        unless @@shutdown_done
          @@shutdown_done = true
          Log.info { "shutting down" }
          Runtime.stop!
          stop_web if controller?(role)
          Log.warn { "jobs still running after #{SHUTDOWN_GRACE.total_seconds.to_i}s, closing anyway" } unless Jobs.wait_for_idle(SHUTDOWN_GRACE, waiting: false)
          if controller?(role)
            Tailscale::PanelNode.stop
            Remote::Controller.stop
            Realtime.shutdown_all("the panel is shutting down")
          end
          Hotdish.db?.try(&.close)
          Hotdish.agent_db?.try(&.close)
          Log.info { "bye" }
        end
      end
      exit 0
    end

    def self.stop_web : Nil
      Web::App.stop
    rescue error
      Log.debug { "web stop: #{error.message}" }
    end
  end
end
