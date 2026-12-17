module Hotdish
  module Remote
    module Join
      class Start
        def initialize(@row : Row, @hostname : String, @arch_text : String, @on_tailscale : Bool, @ip : String?, @now : Time = Time.utc)
        end

        def call : Started
          ip = @ip
          hostname = @hostname
          arch = Installer::Probe.normalize_arch(@arch_text.strip)
          raise Error.new("Hot Dish runs on amd64 and arm64 hosts, this one is #{arch.presence || "unknown"}") unless Artifacts::ARCHES.includes?(arch)
          if @row.running?
            unless @row.source_ip == ip && @row.arch == arch
              raise Error.new("this command is already running on another host. Make a new one on the panel's Hosts page")
            end
            return Started.new(@row.name || "", arch, Instructions.new.binary_sha(arch))
          end
          raise Error.new("this command can't be used any more. Make a new one on the panel's Hosts page") unless @row.status == "waiting"
          name = @row.name || Installer::Probe.parse("hostname=#{hostname.strip[0, 253]}").suggested_name
          begin
            Enrollment.check_name(name)
          rescue error : EnrollmentError
            raise Error.new("#{error.message}. Pick a name for this host on the Hosts page and make a new command")
          end
          if Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ?", name, as: Int64)
            raise Error.new("there's already a host called #{name}. Make a new command on the panel's Hosts page and give this host another name")
          end
          sha = Instructions.new.binary_sha(arch)
          claimed = Hotdish.db.transaction do |conn|
            updated = conn.exec(<<-SQL, name, ip, arch, @on_tailscale || @row.tailscale ? 1 : 0, @row.id, @now.to_unix).rows_affected
              UPDATE host_joins SET status = 'running', name = ?, source_ip = ?, arch = ?, tailscale = ?, step = NULL, updated_at = unixepoch()
              WHERE id = ? AND status = 'waiting' AND expires_at > ?
              SQL
            if updated == 1
              conn.exec("INSERT OR IGNORE INTO enrollment_tokens (host_name, token_hash, expires_at) VALUES (?, ?, ?)", name, @row.token_hash, @row.expires_at)
            end
            updated == 1
          end
          raise Error.new("this command can't be used any more. Make a new one on the panel's Hosts page") unless claimed
          Audit.record("host.join_start", Audit::Actor.new("join", source_ip: ip), target: "join:#{@row.id}", details: {"name" => name, "arch" => arch})
          Watcher.start(@row.id, name, Audit::Actor.new(Repository.new.row_creator(@row.id), source_ip: ip))
          Progress.new.announce(@row.id)
          Started.new(name, arch, sha)
        end
      end
    end
  end
end
