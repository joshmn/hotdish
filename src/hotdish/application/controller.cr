module Hotdish
  class Application
    class Controller
      def start(config : Config) : Nil
        role = config.role
        Hotdish.db = Database.new(Paths.database)
        Hotdish.db.migrate!(CONTROLLER_MIGRATIONS)
        SecretBox.generate_key(Paths.secret_key)
        Hotdish.secret_box = SecretBox.load
        Keys.ensure!
        Remote.panel_role = role
        Remote::PanelMove.adopt_on_boot
        if moved = Remote::PanelMove.moved_to
          Server::Log.info { "this panel moved to #{moved}, serving only the moved page" }
          Server.run_web(config, announce: false)
          return
        end
        Server.register_local_host(config) if role.all?
        Server.converge_local(config)
        Server.install_resumers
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
        Server.start_doctor(config)
        Remote::Controller.start
        Tailscale::PanelNode.start(config.listen, config.port)
        Server.run_web(config)
      end
    end
  end
end
