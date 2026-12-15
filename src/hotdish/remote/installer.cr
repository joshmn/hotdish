require "process"
require "./remote"
require "./enrollment"
require "./controller"
require "../tailscale/tailscale"
require "../host_hardening"
require "./installer/request"
require "./installer/files"
require "./installer/network"
require "./installer/probe"
require "./installer/ssh"
require "./installer/pending"

module Hotdish
  module Remote
    class Installer
      Log = ::Log.for("remote.installer")

      class HardenFailed < Failure
      end

      KIND         = "host.install"
      WAIT_LIMIT   = 2.minutes
      STAGE_FORMAT = /\A\/tmp\/hotdish-install\.[A-Za-z0-9]{6,}\z/

      getter request : Request
      getter actor : Audit::Actor
      getter panel_url : String
      getter reporter : Jobs::Reporter

      UNDO_MESSAGE = "the host didn't come back after its network moved onto a bridge. The change undoes itself within 3 minutes. Wait for that, then try again or use your provider's console"

      property reconnect_interval : Time::Span = 5.seconds
      property reconnect_settle : Time::Span = (Network::APPLY_DELAY + 3).seconds
      property reconnect_limit : Time::Span = 150.seconds

      @token_hash : String? = nil
      @stage : String? = nil
      @installing : String? = nil
      getter use_tailscale : Bool = true

      def self.start(request : Request, actor : Audit::Actor, panel_url : String, pending_id : Int64? = nil) : Int64
        local_id = Hotdish.db.reader.query_one("SELECT id FROM hosts WHERE kind = 'local' LIMIT 1", as: Int64)
        job_id = Jobs.enqueue(KIND, host_id: local_id, actor: actor, params: request.to_params, subject: Jobs::Subject.host_install(pending_id, request.name.presence || request.address)) do |reporter|
          begin
            new(request, actor, panel_url, reporter).run
            pending_id.try { |id| Pending.delete(id) }
          rescue error : HardenFailed
            pending_id.try { |id| Pending.delete(id) }
            raise error
          rescue error
            pending_id.try { |id| Pending.failed(id, error.message || error.class.name) }
            raise error
          end
        end
        pending_id.try { |id| Pending.started(id, job_id) }
        job_id
      end

      def self.panel_url(fallback : String? = nil) : String?
        configured = Settings.string("agent.public_url").strip
        return configured unless configured.empty?
        name = Settings.list("agent.tls_names").find { |entry| !entry.matches?(/\A[\d.:]+\z/) } || Settings.list("agent.tls_names").first?
        if name
          port = Remote.split_address(Remote.listen_address)[1] rescue DEFAULT_PORT
          return "https://#{Remote.host_for_url(name)}:#{port}"
        end
        fallback
      end

      def initialize(@request : Request, @actor : Audit::Actor, @panel_url : String, @reporter : Jobs::Reporter)
      end

      def stage_dir=(path : String) : String
        @stage = path
      end

      def run : Nil
        added = nil
        Ssh.open(request) do |ssh|
          begin
            added = install(ssh)
          rescue error
            discard_token
            raise error
          ensure
            reporter.phase("cleaning up the install files")
            clean_remote(ssh)
          end
        end
        added.try { |(host_id, name)| lock_down(host_id, name) }
      ensure
        @installing.try { |name| HostHardening.done_installing(name) }
      end

      def install(ssh : Ssh) : {Int64, String}
        probe = connect_and_check(ssh)
        name = request.name || probe.suggested_name
        Enrollment.check_name(name)
        if Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ?", name, as: Int64)
          raise Failure.new("there's already a host called #{name}. Pick another name for this one")
        end
        bridge = probe.chosen_bridge(request)
        reporter.log("the host will be called #{name}, and its VMs will use the bridge #{bridge}")
        reporter.check_cancelled!
        tailscale_key = tailscale_key_for(probe, name)
        reporter.check_cancelled!
        stage(ssh)
        reporter.check_cancelled!
        if probe.usable_bridges.empty? && request.create_bridge
          create_bridge(ssh)
          bridge = Network::BRIDGE_NAME
          reporter.check_cancelled!
        else
          cancel_leftover_undo(ssh)
        end
        HostHardening.start_installing(name)
        @installing = name
        reporter.phase("making a one-time enrollment token")
        token = Enrollment.create_token(name, actor)
        @token_hash = Enrollment.hash(token)
        secrets = [token] + [tailscale_key].compact
        write_env(ssh, token, tailscale_key, secrets)
        reporter.check_cancelled!
        run_install(ssh, bridge, secrets)
        host_id = wait_for_host(name)
        Hotdish.db.writer.exec("UPDATE hosts SET tailscale = ? WHERE id = ?", use_tailscale ? 1 : 0, host_id)
        Audit.record("host.install_done", actor, target: "host:#{name}", details: {"address" => request.address})
        reporter.log("#{name} is connected and showing on the hosts page")
        {host_id, name}
      end

      def lock_down(host_id : Int64, name : String) : Nil
        Installer.lock_down(host_id, name, actor, reporter)
      end

      def self.lock_down(host_id : Int64, name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        unless HostHardening::Policy.auto?
          reporter.log("automatic hardening is off in Defaults, so #{name} stays as it is. harden it from Security on its Maintenance tab when you want to")
          return
        end
        reporter.phase("locking #{name} down")
        reporter.log("last step, locking it down: #{HostHardening::Policy.effective(host_id).summary}")
        reporter.log("if the panel can't reach #{name} afterwards, the changes undo themselves within a couple of minutes")
        HostHardening.claim_automatic(host_id)
        Audit.record("host.harden", actor, target: "host:#{name}", details: {"automatic" => "true", "during" => "install"})
        begin
          HostHardening.run_harden(host_id, name, reporter)
        rescue error : Jobs::Cancelled
          raise error
        rescue error
          raise HardenFailed.new("#{name} is added and connected, but locking it down didn't finish: #{error.message}. Open #{name}, go to Security on its Maintenance tab and press Try again")
        end
        reporter.log("#{name} is locked down")
      end

      def connect_and_check(ssh : Ssh) : Probe
        reporter.phase("connecting to #{request.address}")
        result = ssh.exec(Probe.command)
        raise Failure.new(Ssh.explain(result.stderr, request, result.exit_code)) unless result.success?
        fingerprint = ssh.fingerprint || "unknown"
        reporter.log("connected. the host's SSH key is #{fingerprint}")
        reporter.log("if that isn't the key you expect, cancel this job now. nothing has been changed on the host yet")
        Audit.record("host.install", actor, target: "address:#{request.address}", details: {
          "address"     => request.address,
          "port"        => request.port.to_s,
          "username"    => request.username,
          "auth"        => request.password? ? "password" : "key",
          "fingerprint" => fingerprint,
        })
        reporter.phase("checking the host")
        probe = Probe.parse(result.stdout)
        if probe.sudo == "no" && (password = request.password)
          probe = borrow_sudo(ssh, password)
        end
        reporter.log("found #{probe.summary}")
        problems = probe.problems(request)
        raise Failure.new(problems.join(". ")) unless problems.empty?
        reporter.log("the host looks fine")
        if probe.installed
          reporter.log("hotdish is already installed there, so this run installs over it, unless the panel already has a host with this name. to update a host the panel already has, use update on that host instead")
        end
        probe
      end

      def tailscale_key_for(probe : Probe, name : String) : String?
        reporter.phase("checking tailscale")
        if ip = probe.tailscale_ip
          reporter.log("the host is already on tailscale at #{ip}")
          @use_tailscale = true
          return nil
        end
        unless request.tailscale
          raise Failure.new(Installer.needs_public_message) unless Remote.public?
          reporter.log("you picked not to use tailscale on this host, so it connects to the panel at #{panel_url}")
          @use_tailscale = false
          return nil
        end
        key = begin
          Tailscale.auth_key_for(name)
        rescue error : Tailscale::Error
          raise Failure.new("you picked Use Tailscale on this host, but the host isn't on tailscale and the panel couldn't make a key for it: #{error.message}. Fix Tailscale under Settings, Integrations, or log the host in to tailscale yourself, or pick Don't use Tailscale on this host and try again") if Remote.public?
          raise Failure.new("the host isn't on tailscale and the panel couldn't make a key for it: #{error.message}")
        end
        unless key
          raise Failure.new("you picked Use Tailscale on this host, but the host isn't on tailscale and the panel can't make a key for it. Set up Tailscale under Settings, Integrations, or log the host in to tailscale yourself, or pick Don't use Tailscale on this host and try again") if Remote.public?
          raise Failure.new("this host isn't on tailscale yet. Install tailscale on the host and log it in, then try again. Or set a public address for the panel under Defaults and pick Don't use Tailscale on this host")
        end
        reporter.log("made a one-time tailscale key for the host")
        @use_tailscale = true
        key
      end

      def self.needs_public_message : String
        "this panel only takes hosts over tailscale right now. To add a host without tailscale, open Defaults, set How hosts reach this panel to a public address, then try again"
      end

      def install_flags : Array(String)
        flags = [] of String
        flags << "--no-tailscale" unless use_tailscale
        flags + Installer.choice_flags
      end

      def self.choice_flags : Array(String)
        flags = [] of String
        flags << "--no-tailscale-ssh" unless HostHardening::Policy.tailscale_ssh?
        choices = HostHardening::Policy.panel_choices
        flags << "--no-auto-updates" unless choices.updates
        flags << "--no-time-sync" unless choices.time_sync
        flags << "--no-libvirt-guests" unless choices.libvirt_guests
        flags
      end

      def stage(ssh : Ssh) : Nil
        reporter.phase("sending the install files")
        stage = ssh.exec!("mktemp -d /tmp/hotdish-install.XXXXXX").stdout.strip
        raise Failure.new("the host gave back an odd temp folder name, stopping") unless stage.matches?(STAGE_FORMAT)
        @stage = stage
        local = File.join(ssh.dir, "deploy")
        Files.write_to(local)
        binary = Process.executable_path || raise Failure.new("the panel can't find its own binary to send")
        size = File.size(binary)
        reporter.log("copying the install scripts over")
        ssh.copy([local], stage, recursive: true)
        reporter.log("copying the hotdish binary to the host (#{size // 1_000_000} MB), which can take a few minutes on a slow link")
        ssh.copy([binary], "#{stage}/hotdish")
      end

      def self.as_root(username : String, argv : Array(String)) : String
        command = argv.map { |part| Process.quote_posix(part) }.join(" ")
        username == "root" ? command : "sudo -n #{command}"
      end

      def put_file(ssh : Ssh, path : String, content : String) : Nil
        ssh.exec!("umask 077 && cat > #{Process.quote_posix(path)}", input: content)
      end

      def cancel_leftover_undo(ssh : Ssh) : Nil
        pending = ssh.exec("systemctl is-active --quiet #{Network::ROLLBACK_UNIT}.timer", timeout: 20.seconds)
        return unless pending.success?
        reporter.log("an automatic network undo from an earlier try is still waiting. the bridge is already working, so cancelling the undo")
        stopped = ssh.exec(Installer.as_root(request.username, ["sh", "-c", Network::StopRollbackScript.build]), timeout: 30.seconds)
        raise Failure.new("an automatic network undo from an earlier try is still waiting and Hot Dish couldn't cancel it. Wait 3 minutes and try again") unless stopped.success?
      end

      def create_bridge(ssh : Ssh) : Network::State
        stage = @stage || raise Failure.new("nothing was copied to the host yet")
        reporter.phase("moving the host's network onto a bridge")
        reporter.log("this host has no bridge yet, so Hot Dish is making #{Network::BRIDGE_NAME}. the host's connection drops for a few seconds while that happens")
        nic = Network.default_nic(ssh.exec!(Network::ROUTE_COMMAND).stdout)
        reporter.log("the network card carrying the host's internet connection is #{nic}")
        state = Network.read(nic, ssh.exec!(Network::ReadScript.command(nic)).stdout)
        reporter.log("#{state.describe}, its hardware address is #{state.mac}")
        reporter.log("old network files that set up #{nic}: #{state.files.join(", ")}")
        reporter.log("DNS servers to keep: #{state.nameservers.join(", ")}") if state.static?
        timestamp = Time.utc.to_unix
        yaml = Network::Netplan.build(state)
        put_file(ssh, "#{stage}/bridge.yaml", yaml)
        put_file(ssh, "#{stage}/rollback.sh", Network::RollbackScript.build(state, timestamp))
        put_file(ssh, "#{stage}/apply.sh", Network::ApplyScript.build(state, timestamp, stage))
        put_file(ssh, "#{stage}/cloud-init.cfg", Network::CLOUD_INIT_CONTENT)
        reporter.log("the new network file, #{Network::NETPLAN_FILE}:")
        yaml.each_line { |line| reporter.log(line.chomp) }
        reporter.log("backing up the old files to #{Network.backup_dir(timestamp)} and setting a timer that puts everything back in #{Network::ROLLBACK_SECONDS} seconds unless the host comes back")
        reporter.check_cancelled!
        result = ssh.exec(Installer.as_root(request.username, ["sh", "#{stage}/apply.sh"]), timeout: 60.seconds)
        unless result.success? || result.stdout.includes?(Network::SCHEDULED_MARKER)
          detail = result.stderr.strip.lines.last(3).join(" ").presence || "exit code #{result.exit_code}"
          raise Failure.new("couldn't get the network change ready, so nothing was changed: #{detail}")
        end
        reporter.log("the network change is scheduled, so the connection drops in a few seconds")
        ssh.close_master
        wait_for_bridge(ssh, state)
        reporter.log("the host is back on #{Network::BRIDGE_NAME} with its old address and route, cancelling the automatic undo")
        stopped = ssh.exec(Installer.as_root(request.username, ["sh", "-c", Network::StopRollbackScript.build]), timeout: 30.seconds)
        unless stopped.success?
          raise Failure.new("the bridge works, but Hot Dish couldn't cancel the automatic undo, which will put the old network back within 3 minutes. Use your provider's console to check, then try again")
        end
        reporter.log("the network now runs on #{Network::BRIDGE_NAME}, and the old files are in #{Network.backup_dir(timestamp)}")
        state
      end

      def wait_for_bridge(ssh : Ssh, state : Network::State) : Nil
        reporter.log("waiting for the host to come back, trying every #{reconnect_interval.total_seconds.to_i} seconds for up to #{reconnect_limit.total_seconds.to_i} seconds")
        sleep reconnect_settle
        deadline = Time.instant + reconnect_limit
        attempts = 0
        problem = nil
        loop do
          attempts += 1
          reporter.check_cancelled!
          result = ssh.exec(Network::VerifyScript.command(state.nic), timeout: 25.seconds)
          if result.success?
            problem = Network.verify(state, result.stdout)
            if problem.nil?
              reporter.log("the host is reachable again (try #{attempts})")
              return
            end
            reporter.log("the host answered but #{problem}, checking again") if attempts % 3 == 1
          else
            ssh.close_master
            reporter.log("no answer yet, still waiting") if attempts % 3 == 1
          end
          break if Time.instant >= deadline
          sleep reconnect_interval
        end
        raise Failure.new(problem ? "#{UNDO_MESSAGE} (the host answered, but #{problem})" : UNDO_MESSAGE)
      end

      def write_env(ssh : Ssh, token : String, tailscale_key : String?, secrets : Array(String)) : Nil
        stage = @stage || raise Failure.new("nothing was copied to the host yet")
        lines = ["HOTDISH_NONINTERACTIVE=1", "HOTDISH_ENROLL_TOKEN=#{token}"]
        lines << "TS_AUTHKEY=#{tailscale_key}" if tailscale_key
        content = Installer.env_file(lines)
        ssh.exec!("umask 077 && cat > #{Process.quote_posix("#{stage}/env")}", input: content, redact: secrets)
      end

      def self.env_file(lines : Array(String)) : String
        lines.map do |line|
          key, _, value = line.partition('=')
          "#{key}=#{Process.quote_posix(value)}\n"
        end.join
      end

      def self.install_command(stage : String, username : String, panel_url : String, bridge : String, flags : Array(String) = [] of String) : String
        script = "set -a; . \"$1\"; set +a; shift; exec bash \"$@\""
        parts = [
          "bash", "-c", script, "hotdish-install",
          "#{stage}/env", "#{stage}/deploy/install.sh",
          "--role", "agent",
          "--binary", "#{stage}/hotdish",
          "--deploy-dir", "#{stage}/deploy",
          "--panel", panel_url,
          "--bridge", bridge,
          "--no-harden",
        ] + flags
        quoted = parts.map { |part| Process.quote_posix(part) }.join(" ")
        username == "root" ? quoted : "sudo -n #{quoted}"
      end

      def run_install(ssh : Ssh, bridge : String, secrets : Array(String)) : Nil
        stage = @stage || raise Failure.new("nothing was copied to the host yet")
        reporter.phase("installing on the host, this can take a few minutes")
        command = Installer.install_command(stage, request.username, panel_url, bridge, install_flags)
        code = ssh.stream(command, secrets) do |line|
          reporter.log(line) unless line.blank?
          reporter.check_cancelled!
        end
        raise Failure.new("the install script on the host failed (exit code #{code}). The log above says why") unless code == 0
      end

      def wait_for_host(name : String) : Int64
        reporter.phase("waiting for #{name} to connect to the panel")
        deadline = Time.instant + WAIT_LIMIT
        loop do
          reporter.check_cancelled!
          id = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? AND kind = 'remote'", name, as: Int64)
          if id && Remote::Controller.registry.remote?(id).try(&.online?)
            Hotdish.db.writer.exec("UPDATE hosts SET address = ? WHERE id = ?", request.address, id)
            return id
          end
          break if Time.instant > deadline
          sleep 2.seconds
        end
        raise Failure.new("the install finished but #{name} hasn't connected to the panel after #{WAIT_LIMIT.total_minutes.to_i} minutes. It shows up on the hosts page if it connects later. To see why, run this on the host: sudo journalctl -u hotdish -n 50")
      end

      def discard_token : Nil
        if digest = @token_hash
          Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE token_hash = ? AND used_at IS NULL", digest)
        end
      rescue error
        Log.warn(exception: error) { "couldn't discard the enrollment token" }
      end

      TEMP_SUDOERS = "/etc/sudoers.d/hotdish-install-temporary"

      @borrowed_sudo = false

      def borrow_sudo(ssh : Ssh, password : String) : Probe
        reporter.log("#{request.username} needs a password for sudo, so Hot Dish is using the one you typed and setting up temporary passwordless sudo for this install")
        line = "#{request.username} ALL=(ALL) NOPASSWD:ALL"
        script = "umask 0337; printf '%s\\n' #{Process.quote_posix(line)} > #{TEMP_SUDOERS}.new && visudo -cqf #{TEMP_SUDOERS}.new && mv #{TEMP_SUDOERS}.new #{TEMP_SUDOERS}"
        granted = ssh.exec("sudo -S -p '' sh -c #{Process.quote_posix(script)}", input: "#{password}\n", timeout: 30.seconds)
        unless granted.success?
          raise Failure.new("#{request.username} couldn't use sudo with that password. Check that it's in the sudo group, or log in as root")
        end
        @borrowed_sudo = true
        again = ssh.exec(Probe.command)
        raise Failure.new(Ssh.explain(again.stderr, request, again.exit_code)) unless again.success?
        Probe.parse(again.stdout)
      end

      def clean_remote(ssh : Ssh) : Nil
        if stage = @stage
          ssh.exec("rm -rf #{Process.quote_posix(stage)}", timeout: 30.seconds)
        end
        if @borrowed_sudo
          return_sudo(ssh)
        end
      rescue error
        Log.warn(exception: error) { "couldn't clean up on the host" }
        reporter.log("couldn't clean up on the host: #{error.message}")
        reporter.log(LEFT_SUDO) if @borrowed_sudo
      end

      LEFT_SUDO = "the temporary passwordless sudo may still be there. log in and run: sudo rm -f #{TEMP_SUDOERS}"

      private def return_sudo(ssh : Ssh) : Nil
        removed = ssh.exec("sudo -n rm -f #{TEMP_SUDOERS}", timeout: 30.seconds)
        unless removed.success?
          raise Error.new("sudo said #{removed.stderr.strip.presence || "exit #{removed.exit_code}"}")
        end
        @borrowed_sudo = false
        reporter.log("removed the temporary sudo access")
      end
    end
  end
end
