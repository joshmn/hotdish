module Hotdish
  module Remote
    module Join
      class Create
        def initialize(@name : String?, @tailscale : Bool, @create_bridge : Bool, @agent_url : String, @web_base : String?, @actor : Audit::Actor, @now : Time = Time.utc)
        end

        def call : Created
          web_base = @web_base
          tailscale = @tailscale
          name = @name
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
          raise Error.new("the panel's address for hosts doesn't look right (#{@agent_url}). Check it under Settings, Defaults") unless @agent_url.matches?(URL_FORMAT)
          base = web_base.try { |value| value.matches?(URL_FORMAT) ? value : nil }
          trusted = !base.nil?
          address = base || @agent_url
          Repository.new.sweep(@now.to_unix)
          PKI.ensure_ca
          token = Random::Secure.urlsafe_base64(24)
          expires = (@now + TTL).to_unix
          id = Hotdish.db.writer.exec(<<-SQL, Enrollment.hash(Token.new.full_token(token)), chosen, tailscale ? 1 : 0, @create_bridge ? 1 : 0, @agent_url, address, trusted ? 1 : 0, @actor.name, expires).last_insert_id
            INSERT INTO host_joins (token_hash, name, tailscale, create_bridge, agent_url, base_url, trusted, created_by, expires_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            SQL
          Audit.record("host.join_command", @actor, target: "join:#{id}", details: {
            "name"      => chosen || "",
            "address"   => address,
            "tailscale" => tailscale.to_s,
            "bridge"    => @create_bridge.to_s,
            "expires"   => "1h",
          })
          row = Repository.new.find(id) || raise Error.new("the join command went missing")
          Created.new(row, token, Instructions.new.command(address, token, trusted))
        end
      end
    end
  end
end
