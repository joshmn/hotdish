module Hotdish
  module Remote
    module Join
      class Watcher
        getter id : Int64
        getter name : String
        getter actor : Audit::Actor
        getter reporter : Jobs::Reporter

        def self.start(id : Int64, name : String, actor : Audit::Actor) : Int64
          local_id = Hotdish.db.reader.query_one("SELECT id FROM hosts WHERE kind = 'local' LIMIT 1", as: Int64)
          job_id = Jobs.enqueue(KIND, host_id: local_id, actor: actor, params: {"name" => name}, subject: Jobs::Subject.host_install(nil, name)) do |reporter|
            new(id, name, actor, reporter).run
          end
          Hotdish.db.writer.exec("UPDATE host_joins SET job_id = ? WHERE id = ?", job_id, id)
          job_id
        end

        def initialize(@id : Int64, @name : String, @actor : Audit::Actor, @reporter : Jobs::Reporter)
        end

        def run : Nil
          HostHardening.start_installing(name)
          begin
            host_id = follow
          rescue error : Jobs::Cancelled
            Join.failed(id, "cancelled")
            raise error
          rescue error
            Join.failed(id, error.message || error.class.name)
            raise error
          ensure
            HostHardening.done_installing(name)
          end
          Installer.lock_down(host_id, name, actor, reporter)
        end

        def follow : Int64
          row = Join.find(id) || raise Installer::Failure.new("the join was cancelled")
          reporter.phase("setting up #{name}")
          reporter.log("the join command started on #{row.source_ip || "a host"} (#{row.arch || "unknown"}), and the host will be called #{name}")
          reporter.log("the rest happens on the host itself. this log follows along as it reports in")
          loop do
            reporter.check_cancelled!
            raise Installer::Failure.new("the panel is shutting down") if Runtime.stopping?
            row = Join.find(id) || raise Installer::Failure.new("the join was cancelled on the Hosts page")
            note_progress(row)
            if host_id = online_host
              connected(host_id, row)
              return host_id
            end
            now = Time.utc.to_unix
            if used = Join.consumed_at(row)
              if now - used > Join.connect_limit.total_seconds
                raise Installer::Failure.new("#{name} enrolled but hasn't connected to the panel yet. It shows up on the Hosts page if it connects later. To see why, run this on the host: sudo journalctl -u hotdish -n 50")
              end
            elsif row.expired?(now)
              raise Installer::Failure.new("the join command expired before #{name} finished setting up. Make a new one on the Hosts page and run it on the host")
            end
            sleep Join.poll_interval
          end
        end

        @seen : String? = nil
        @heard : Time::Instant = Time.instant
        @warned = false

        def note_progress(row : Row) : Nil
          if row.step != @seen
            @seen = row.step
            @heard = Time.instant
            @warned = false
            row.step_text.try { |text| reporter.log(text) }
          elsif !@warned && Time.instant - @heard >= Join.quiet_after
            @warned = true
            reporter.log(Join.quiet_text(row.step, Join.quiet_after))
          end
        end

        def online_host : Int64?
          host_id = Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? AND kind = 'remote'", name, as: Int64)
          return nil unless host_id
          Remote::Controller.registry.remote?(host_id).try(&.online?) ? host_id : nil
        end

        def connected(host_id : Int64, row : Row) : Nil
          address = row.source_ip.try { |ip| ip.starts_with?("127.") || ip == "::1" ? nil : ip }
          Hotdish.db.writer.exec("UPDATE hosts SET tailscale = ?, address = COALESCE(address, ?) WHERE id = ?", row.tailscale ? 1 : 0, address, host_id)
          Audit.record("host.install_done", actor, target: "host:#{name}", details: {"address" => address || "", "via" => "join"})
          Join.connected(id)
          reporter.log("#{name} is connected and showing on the hosts page")
        end
      end
    end
  end
end
