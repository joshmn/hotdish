require "process"
require "./remote"
require "./enrollment"
require "./controller"
require "../tailscale/tailscale"
require "./installer/request"
require "./installer/files"
require "./installer/probe"
require "./installer/ssh"

module Hotdish
  module Remote
    class Installer
      Log = ::Log.for("remote.installer")

      KIND         = "host.install"
      WAIT_LIMIT   = 2.minutes
      STAGE_FORMAT = /\A\/tmp\/hotdish-install\.[A-Za-z0-9]{6,}\z/

      getter request : Request
      getter actor : Audit::Actor
      getter panel_url : String
      getter reporter : Jobs::Reporter

      @token_hash : String? = nil
      @stage : String? = nil

      def self.start(request : Request, actor : Audit::Actor, panel_url : String) : Int64
        local_id = Hotdish.db.reader.query_one("SELECT id FROM hosts WHERE kind = 'local' LIMIT 1", as: Int64)
        Jobs.enqueue(KIND, host_id: local_id, actor: actor.name, params: request.to_params) do |reporter|
          new(request, actor, panel_url, reporter).run
        end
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

      def run : Nil
        Ssh.open(request) do |ssh|
          begin
            install(ssh)
          rescue error
            discard_token
            raise error
          ensure
            reporter.phase("cleaning up the install files")
            clean_remote(ssh)
          end
        end
      end

      def install(ssh : Ssh) : Nil
        probe = connect_and_check(ssh)
        name = request.name || probe.suggested_name
        Enrollment.check_name(name)
        if Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ?", name, as: Int64)
          raise Failure.new("there's already a host called #{name}. pick another name for this server")
        end
        bridge = probe.chosen_bridge(request)
        reporter.log("the host will be called #{name}, and its VMs will use the bridge #{bridge}")
        reporter.check_cancelled!
        tailscale_key = tailscale_key_for(probe, name)
        reporter.check_cancelled!
        stage(ssh)
        reporter.check_cancelled!
        reporter.phase("making a one-time enrollment token")
        token = Enrollment.create_token(name, actor)
        @token_hash = Enrollment.hash(token)
        secrets = [token] + [tailscale_key].compact
        write_env(ssh, token, tailscale_key, secrets)
        reporter.check_cancelled!
        run_install(ssh, bridge, secrets)
        wait_for_host(name)
        Audit.record("host.install_done", actor, target: "host:#{name}", details: {"address" => request.address})
        reporter.log("#{name} is connected and showing on the hosts page")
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
        reporter.log("found #{probe.summary}")
        problems = probe.problems(request)
        raise Failure.new(problems.join(". ")) unless problems.empty?
        reporter.log("the host looks fine")
        if probe.installed
          reporter.log("hotdish is already installed there, so this run updates it")
        end
        probe
      end

      def tailscale_key_for(probe : Probe, name : String) : String?
        reporter.phase("checking tailscale")
        if ip = probe.tailscale_ip
          reporter.log("the host is already on tailscale at #{ip}")
          return nil
        end
        key = begin
          Tailscale.auth_key_for(name)
        rescue error : Tailscale::Error
          raise Failure.new("the host isn't on tailscale and the panel couldn't make a key for it: #{error.message}")
        end
        raise Failure.new("this server isn't on tailscale yet. install tailscale on the server and log it in, then try again") unless key
        reporter.log("made a one-time tailscale key for the host")
        key
      end

      def stage(ssh : Ssh) : Nil
        reporter.phase("copying the install scripts over")
        stage = ssh.exec!("mktemp -d /tmp/hotdish-install.XXXXXX").stdout.strip
        raise Failure.new("the host gave back an odd temp folder name, stopping") unless stage.matches?(STAGE_FORMAT)
        @stage = stage
        local = File.join(ssh.dir, "deploy")
        Files.write_to(local)
        binary = Process.executable_path || raise Failure.new("the panel can't find its own binary to send")
        size = File.size(binary)
        reporter.log("copying the install scripts over")
        ssh.copy([local], stage, recursive: true)
        reporter.log("sending the panel's own program (#{size // 1_000_000} MB), this takes a minute")
        ssh.copy([binary], "#{stage}/hotdish")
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

      def self.install_command(stage : String, username : String, panel_url : String, bridge : String) : String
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
        ]
        quoted = parts.map { |part| Process.quote_posix(part) }.join(" ")
        username == "root" ? quoted : "sudo -n #{quoted}"
      end

      def run_install(ssh : Ssh, bridge : String, secrets : Array(String)) : Nil
        stage = @stage || raise Failure.new("nothing was copied to the host yet")
        reporter.phase("installing on the host, this can take a few minutes")
        command = Installer.install_command(stage, request.username, panel_url, bridge)
        code = ssh.stream(command, secrets) do |line|
          reporter.log(line) unless line.blank?
          reporter.check_cancelled!
        end
        raise Failure.new("the install script on the server failed (exit code #{code}). the lines above say why") unless code == 0
      end

      def wait_for_host(name : String) : Nil
        reporter.phase("waiting for #{name} to connect to the panel")
        deadline = Time.monotonic + WAIT_LIMIT
        loop do
          reporter.check_cancelled!
          id = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? AND kind = 'remote'", name, as: Int64)
          return if id && Remote::Controller.registry.remote?(id).try(&.online?)
          break if Time.monotonic > deadline
          sleep 2.seconds
        end
        raise Failure.new("the install finished but #{name} hasn't connected yet. it should show up on the hosts page if it connects later. on the server, run: sudo journalctl -u hotdish -n 50")
      end

      def discard_token : Nil
        if digest = @token_hash
          Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE token_hash = ? AND used_at IS NULL", digest)
        end
      rescue error
        Log.warn(exception: error) { "couldn't discard the enrollment token" }
      end

      def clean_remote(ssh : Ssh) : Nil
        stage = @stage || return
        ssh.exec("rm -rf #{Process.quote_posix(stage)}", timeout: 30.seconds)
      rescue error
        Log.warn(exception: error) { "couldn't clean up the staging folder on the server" }
      end
    end
  end
end
