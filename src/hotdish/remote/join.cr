require "./join/repository"
require "./join/token"
require "./join/instructions"
require "./join/create"
require "./join/start"
require "./join/cancel"
require "./join/progress"
require "./join/tailscale_key"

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
        Progress.new.view(row, now)
      end

      def self.announce(id : Int64) : Nil
        Progress.new.announce(id)
      end

      COLUMNS = "id, token_hash, name, tailscale, create_bridge, agent_url, base_url, trusted, status, step, error, source_ip, arch, job_id, expires_at, created_at"
      TYPES   = {Int64, String, String?, Int64, Int64, String, String, Int64, String, String?, String?, String?, String?, Int64?, Int64, Int64}

      class_property poll_interval : Time::Span = 2.seconds
      class_property connect_limit : Time::Span = 10.minutes
      class_property quiet_after : Time::Span = 5.minutes

      def self.quiet_text(step : String?, span : Time::Span) : String
        Progress.new.quiet_text(step, span)
      end

      def self.row_from(values) : Row
        Repository.new.row_from(values)
      end

      def self.find(id : Int64) : Row?
        Repository.new.find(id)
      end

      def self.full_token(token : String) : String
        Token.new.full_token(token)
      end

      def self.digest(token : String) : String?
        Token.new.digest(token)
      end

      def self.lookup(token : String) : Row?
        Repository.new.lookup(token)
      end

      def self.consumed?(row : Row) : Bool
        Repository.new.consumed?(row)
      end

      def self.usable?(row : Row, now : Int64 = Time.utc.to_unix) : Bool
        Repository.new.usable?(row, now)
      end

      def self.pending(now : Int64 = Time.utc.to_unix) : Array(Row)
        Repository.new.pending(now)
      end

      def self.sweep(now : Int64 = Time.utc.to_unix) : Nil
        Repository.new.sweep(now)
      end

      def self.web_base(host_header : String?, https : Bool, public : Bool) : String?
        Instructions.new.web_base(host_header, https, public)
      end

      def self.command(base : String, token : String, trusted : Bool) : String
        Instructions.new.command(base, token, trusted)
      end

      def self.note(trusted : Bool) : String?
        Instructions.new.note(trusted)
      end

      def self.create(name : String?, tailscale : Bool, create_bridge : Bool, agent_url : String, web_base : String?, actor : Audit::Actor, now : Time = Time.utc) : Created
        Create.new(name, tailscale, create_bridge, agent_url, web_base, actor, now).call
      end

      def self.cancel(id : Int64, actor : Audit::Actor) : Row?
        Cancel.new(id, actor).call
      end

      def self.start(row : Row, hostname : String, arch_text : String, on_tailscale : Bool, ip : String?, now : Time = Time.utc) : Started
        Start.new(row, hostname, arch_text, on_tailscale, ip, now).call
      end

      def self.row_creator(id : Int64) : String
        Repository.new.row_creator(id)
      end

      def self.binary_sha(arch : String) : String
        Instructions.new.binary_sha(arch)
      end

      def self.other_arch_message(arch : String, reason : String?) : String
        Instructions.new.other_arch_message(arch, reason)
      end

      def self.progress(row : Row, step : String) : Nil
        Progress.new.progress(row, step)
      end

      def self.tailscale_key(row : Row, ip : String?) : String
        TailscaleKey.new.tailscale_key(row, ip)
      end

      def self.status(row : Row) : String
        Progress.new.status(row)
      end

      def self.failed(id : Int64, message : String) : Nil
        Progress.new.failed(id, message)
      end

      def self.connected(id : Int64) : Nil
        Progress.new.connected(id)
      end

      def self.consumed_at(row : Row) : Int64?
        Repository.new.consumed_at(row)
      end
    end
  end
end

require "./join/watcher"
require "./join/script"
require "./join/endpoints"
