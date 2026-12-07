require "./remote"
require "./enrollment"
require "./pki"
require "./installer"
require "./join/artifacts"

module Hotdish
  module Remote
    module Join
      TTL          = Enrollment::TTL
      TOKEN_FORMAT = /\A[A-Za-z0-9_-]{32}\z/
      URL_FORMAT   = /\Ahttps:\/\/(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::\d{1,5})?\z/
      HOST_HEADER  = /\A(?:[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?)(?::\d{1,5})?\z/
      STATUS_GRACE = 2.hours
      KIND         = "host.join"

      STEPS = {
        "downloaded"  => "the host downloaded Hot Dish and the install files and checked them",
        "bridge"      => "the host is moving its network onto a bridge, its connection drops for a few seconds",
        "bridge_done" => "the bridge is up",
        "installing"  => "the host is running the installer, this takes a few minutes",
        "installed"   => "the installer finished, waiting for the host to connect",
        "failed"      => "the command stopped on the host with an error. The host's screen, or /var/log/hotdish-join.log on it, says why. Fix it and run the same command again on the same host, or cancel this on the Hosts page",
      }

      class Error < Remote::Error
      end

      record Row,
        id : Int64,
        token_hash : String,
        name : String?,
        tailscale : Bool,
        create_bridge : Bool,
        agent_url : String,
        base_url : String,
        trusted : Bool,
        status : String,
        step : String?,
        error : String?,
        source_ip : String?,
        arch : String?,
        job_id : Int64?,
        expires_at : Int64,
        created_at : Int64 do
        def label : String
          name || "New host"
        end

        def failed? : Bool
          status == "failed"
        end

        def running? : Bool
          status == "running"
        end

        def expired?(now : Int64 = Time.utc.to_unix) : Bool
          expires_at <= now
        end

        def minutes_left(now : Int64 = Time.utc.to_unix) : Int64
          {(expires_at - now + 59) // 60, 0_i64}.max
        end

        def step_text : String?
          step.try { |value| STEPS[value]? }
        end
      end

      record Created, row : Row, token : String, command : String do
        def to_json_hash
          {
            id:          row.id,
            name:        row.name,
            command:     command,
            address:     row.base_url,
            agent_url:   row.agent_url,
            trusted:     row.trusted,
            tailscale:   row.tailscale,
            bridge:      row.create_bridge,
            expires_at:  row.expires_at,
            single_use:  true,
            expires_in:  TTL.total_seconds.to_i,
            note:        Join.note(row.trusted),
            server_must: "the host must be able to reach #{row.base_url} and #{row.agent_url}",
          }
        end
      end

      record Started, name : String, arch : String, binary_sha : String

      record View, status : String, job_id : Int64?, error : String?, step : String?, minutes_left : Int64 do
        include JSON::Serializable
      end

      def self.view(row : Row?, now : Int64 = Time.utc.to_unix) : View
        return View.new("gone", nil, nil, nil, 0_i64) unless row
        status = row.status == "waiting" && row.expired?(now) ? "expired" : row.status
        View.new(status, row.job_id, row.error, row.step_text, row.minutes_left(now))
      end

      def self.announce(id : Int64) : Nil
        Events.publish("join:#{id}", "status", view(find(id)))
      end

      COLUMNS = "id, token_hash, name, tailscale, create_bridge, agent_url, base_url, trusted, status, step, error, source_ip, arch, job_id, expires_at, created_at"
      TYPES   = {Int64, String, String?, Int64, Int64, String, String, Int64, String, String?, String?, String?, String?, Int64?, Int64, Int64}

      class_property poll_interval : Time::Span = 2.seconds
      class_property connect_limit : Time::Span = 10.minutes
      class_property quiet_after : Time::Span = 5.minutes

      def self.quiet_text(step : String?, span : Time::Span) : String
        minutes = {span.total_minutes.round.to_i, 1}.max
        waited = minutes == 1 ? "a minute" : "#{minutes} minutes"
        if step == "bridge"
          "no word from the host for #{waited} since it started moving its network onto the bridge. If the bridge didn't work, the host puts its old network back by itself within 3 minutes and the command stops there. If you still can't reach the host, use your provider's console and read /var/log/hotdish-join.log on it"
        else
          "no word from the host for #{waited}. The command may still be working, or it may have stopped or lost its connection to the panel. /var/log/hotdish-join.log on the host says which"
        end
      end

      def self.row_from(values) : Row
        id, digest, name, tailscale, bridge, agent, base, trusted, status, step, error, ip, arch, job, expires, created = values
        Row.new(id, digest, name, tailscale == 1, bridge == 1, agent, base, trusted == 1, status, step, error, ip, arch, job, expires, created)
      end

      def self.find(id : Int64) : Row?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM host_joins WHERE id = ?", id, as: TYPES).try { |values| row_from(values) }
      end

      def self.full_token(token : String) : String
        "#{token}.#{PKI.ca_fingerprint}"
      end

      def self.digest(token : String) : String?
        return nil unless token.matches?(TOKEN_FORMAT)
        Enrollment.hash(full_token(token))
      end

      def self.lookup(token : String) : Row?
        value = digest(token) || return nil
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM host_joins WHERE token_hash = ?", value, as: TYPES).try { |values| row_from(values) }
      end

      def self.consumed?(row : Row) : Bool
        !Hotdish.db.reader.query_one?("SELECT used_at FROM enrollment_tokens WHERE token_hash = ?", row.token_hash, as: Int64?).nil?
      end

      def self.usable?(row : Row, now : Int64 = Time.utc.to_unix) : Bool
        !row.expired?(now) && !row.failed? && !consumed?(row)
      end

      def self.pending(now : Int64 = Time.utc.to_unix) : Array(Row)
        sweep(now)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM host_joins WHERE status != 'connected' AND (expires_at > ? OR status = 'running') ORDER BY created_at", now, as: TYPES).map { |values| row_from(values) }
      end

      def self.sweep(now : Int64 = Time.utc.to_unix) : Nil
        stale = now - STATUS_GRACE.total_seconds.to_i64
        Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE used_at IS NULL AND token_hash IN (SELECT token_hash FROM host_joins WHERE (expires_at <= ? AND status != 'running') OR expires_at <= ?)", now, stale)
        Hotdish.db.writer.exec("DELETE FROM host_joins WHERE (expires_at <= ? AND status != 'running') OR expires_at <= ?", now, stale)
      end

      def self.web_base(host_header : String?, https : Bool, public : Bool) : String?
        header = host_header.try(&.strip) || return nil
        return nil unless header.matches?(HOST_HEADER)
        host, _, port = header.partition(':')
        return nil if host.downcase == "localhost" || Socket::IPAddress.valid?(host) || !host.includes?('.')
        tailnet = host.downcase.ends_with?(".ts.net")
        return nil if tailnet && public
        return nil unless https || (tailnet && port.empty?)
        "https://#{header.downcase}"
      end

      def self.command(base : String, token : String, trusted : Bool) : String
        flags = trusted ? "-fsSL" : "-fsSLk"
        "curl #{flags} #{base}/join/#{token} | sudo bash"
      end

      def self.note(trusted : Bool) : String?
        return nil if trusted
        "-k skips the certificate check, which is fine over Tailscale. On the public internet, open the panel at an https address and make the command from there instead."
      end

      def self.create(name : String?, tailscale : Bool, create_bridge : Bool, agent_url : String, web_base : String?, actor : Audit::Actor, now : Time = Time.utc) : Created
        chosen = name.try(&.strip).presence
        if chosen
          raise Error.new("host names are letters, numbers, dots, dashes and underscores") unless chosen.matches?(Enrollment::NAME_FORMAT)
          begin
            Enrollment.check_name(chosen)
          rescue error : EnrollmentError
            raise Error.new(error.message || "#{chosen} can't be used")
          end
          raise Error.new("there's already a host called #{chosen}. Pick another name") if Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ?", chosen, as: Int64)
        end
        raise Error.new(Installer.needs_public_message) if !tailscale && !Remote.public?
        raise Error.new("the panel's address for hosts doesn't look right (#{agent_url}). Check it under Settings, Defaults") unless agent_url.matches?(URL_FORMAT)
        base = web_base.try { |value| value.matches?(URL_FORMAT) ? value : nil }
        trusted = !base.nil?
        address = base || agent_url
        sweep(now.to_unix)
        PKI.ensure_ca
        token = Random::Secure.urlsafe_base64(24)
        expires = (now + TTL).to_unix
        id = Hotdish.db.writer.exec(<<-SQL, Enrollment.hash(full_token(token)), chosen, tailscale ? 1 : 0, create_bridge ? 1 : 0, agent_url, address, trusted ? 1 : 0, actor.name, expires).last_insert_id
          INSERT INTO host_joins (token_hash, name, tailscale, create_bridge, agent_url, base_url, trusted, created_by, expires_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        Audit.record("host.join_command", actor, target: "join:#{id}", details: {
          "name"      => chosen || "",
          "address"   => address,
          "tailscale" => tailscale.to_s,
          "bridge"    => create_bridge.to_s,
          "expires"   => "1h",
        })
        row = find(id) || raise Error.new("the join command went missing")
        Created.new(row, token, command(address, token, trusted))
      end

      def self.cancel(id : Int64, actor : Audit::Actor) : Row?
        row = find(id) || return nil
        Hotdish.db.transaction do |conn|
          conn.exec("DELETE FROM enrollment_tokens WHERE token_hash = ? AND used_at IS NULL", row.token_hash)
          conn.exec("DELETE FROM host_joins WHERE id = ?", id)
        end
        Audit.record("host.join_cancel", actor, target: "join:#{id}", details: {"name" => row.name || ""})
        announce(id)
        row
      end

      def self.start(row : Row, hostname : String, arch_text : String, on_tailscale : Bool, ip : String?, now : Time = Time.utc) : Started
        arch = Installer::Probe.normalize_arch(arch_text.strip)
        raise Error.new("Hot Dish runs on amd64 and arm64 hosts, this one is #{arch.presence || "unknown"}") unless Artifacts::ARCHES.includes?(arch)
        if row.running?
          unless row.source_ip == ip && row.arch == arch
            raise Error.new("this command is already running on another host. Make a new one on the panel's Hosts page")
          end
          return Started.new(row.name || "", arch, binary_sha(arch))
        end
        raise Error.new("this command can't be used any more. Make a new one on the panel's Hosts page") unless row.status == "waiting"
        name = row.name || Installer::Probe.parse("hostname=#{hostname.strip[0, 253]}").suggested_name
        begin
          Enrollment.check_name(name)
        rescue error : EnrollmentError
          raise Error.new("#{error.message}. Pick a name for this host on the Hosts page and make a new command")
        end
        if Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ?", name, as: Int64)
          raise Error.new("there's already a host called #{name}. Make a new command on the panel's Hosts page and give this host another name")
        end
        sha = binary_sha(arch)
        claimed = Hotdish.db.transaction do |conn|
          updated = conn.exec(<<-SQL, name, ip, arch, on_tailscale || row.tailscale ? 1 : 0, row.id, now.to_unix).rows_affected
            UPDATE host_joins SET status = 'running', name = ?, source_ip = ?, arch = ?, tailscale = ?, step = NULL, updated_at = unixepoch()
            WHERE id = ? AND status = 'waiting' AND expires_at > ?
            SQL
          if updated == 1
            conn.exec("INSERT OR IGNORE INTO enrollment_tokens (host_name, token_hash, expires_at) VALUES (?, ?, ?)", name, row.token_hash, row.expires_at)
          end
          updated == 1
        end
        raise Error.new("this command can't be used any more. Make a new one on the panel's Hosts page") unless claimed
        Audit.record("host.join_start", Audit::Actor.new("join", source_ip: ip), target: "join:#{row.id}", details: {"name" => name, "arch" => arch})
        Watcher.start(row.id, name, Audit::Actor.new(row_creator(row.id), source_ip: ip))
        announce(row.id)
        Started.new(name, arch, sha)
      end

      def self.row_creator(id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT created_by FROM host_joins WHERE id = ?", id, as: String) || "system"
      end

      def self.binary_sha(arch : String) : String
        Artifacts.binary_sha(arch)
      rescue error : Artifacts::Unavailable
        raise Error.new(other_arch_message(arch, error.message))
      end

      def self.other_arch_message(arch : String, reason : String?) : String
        "This host is #{arch} and this panel is #{Artifacts.panel_arch}. #{reason}. Install Hot Dish on this host yourself instead: on the panel's Hosts page, under Install it yourself instead, make a token, then follow Adding a host, The manual route, in the docs"
      end

      def self.progress(row : Row, step : String) : Nil
        raise Error.new("unknown step") unless STEPS.has_key?(step)
        raise Error.new("this command hasn't started yet") unless row.running?
        Hotdish.db.writer.exec("UPDATE host_joins SET step = ?, updated_at = unixepoch() WHERE id = ?", step, row.id)
        announce(row.id)
      end

      def self.tailscale_key(row : Row, ip : String?) : String
        raise Error.new("this command hasn't started yet") unless row.running?
        name = row.name || raise Error.new("this command hasn't started yet")
        public = Remote.public?
        key = begin
          Tailscale.auth_key_for(name)
        rescue error : Tailscale::Error
          raise Error.new("the host isn't on Tailscale and the panel couldn't make a key for it: #{error.message}. #{public ? "Fix Tailscale under Settings, Integrations, or log this host in to Tailscale yourself, or make a new command with Don't use Tailscale" : "Log this host in to Tailscale yourself and run the command again"}")
        end
        unless key
          raise Error.new("the host isn't on Tailscale and the panel can't make a key for it. #{public ? "Set up Tailscale under Settings, Integrations, or log this host in to Tailscale yourself, or make a new command with Don't use Tailscale" : "Log this host in to Tailscale yourself and run the command again"}")
        end
        Audit.record("host.join_tailscale_key", Audit::Actor.new("join", source_ip: ip), target: "join:#{row.id}", details: {"name" => name})
        key
      end

      def self.status(row : Row) : String
        return "connected" if row.status == "connected"
        name = row.name || return "waiting"
        id = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? AND kind = 'remote'", name, as: Int64)
        return "waiting" unless id
        Remote::Controller.registry.remote?(id).try(&.online?) ? "connected" : "waiting"
      end

      def self.failed(id : Int64, message : String) : Nil
        Hotdish.db.writer.exec("UPDATE host_joins SET status = 'failed', error = ?, updated_at = unixepoch() WHERE id = ?", message[0, 1000], id)
        Hotdish.db.writer.exec("DELETE FROM enrollment_tokens WHERE used_at IS NULL AND token_hash IN (SELECT token_hash FROM host_joins WHERE id = ?)", id)
        announce(id)
      end

      def self.connected(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE host_joins SET status = 'connected', step = NULL, updated_at = unixepoch() WHERE id = ?", id)
        announce(id)
      end

      def self.consumed_at(row : Row) : Int64?
        Hotdish.db.reader.query_one?("SELECT used_at FROM enrollment_tokens WHERE token_hash = ?", row.token_hash, as: Int64?)
      end
    end
  end
end

require "./join/watcher"
require "./join/script"
require "./join/endpoints"
