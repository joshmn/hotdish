module Hotdish
  module Remote
    module Controller
      class AgentUpgrade
        def upgrade_agent(host_id : Int64, actor : Audit::Actor) : Int64
          remote = Controller.registry.remote?(host_id)
          raise Host::AgentUnavailable.new("that host isn't connected") unless remote && remote.online?
          version = Hotdish::VERSION
          name = remote.name
          Audit.record("host.upgrade_agent", actor, target: "host:#{name}", details: {"version" => version})
          Jobs.enqueue("host.agent_upgrade", host_id: host_id, actor: actor, params: {"version" => version}, subject: Jobs::Subject.host(host_id, name)) do |reporter|
            run_agent_upgrade(host_id, name, version, reporter)
          end
        end

        def resume_agent_upgrade(job : Jobs::Job, reporter : Jobs::Reporter) : Nil
          version = begin
            JSON.parse(job.params)["version"]?.try(&.as_s?)
          rescue JSON::ParseException
            nil
          end
          raise Host::Error.new("this job doesn't record which version to update to") unless version
          run_agent_upgrade(job.host_id, Controller.host_name(job.host_id) || "host #{job.host_id}", version, reporter, job.started_at)
        end

        def run_agent_upgrade(host_id : Int64, name : String, version : String, reporter : Jobs::Reporter, since : Int64? = nil) : Nil
          started = since || Remote.now
          before = Hotdish.db.reader.query_one?("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String?)
          if before == version
            reporter.log("#{name} is already on #{version}, nothing to update")
            return
          end
          reporter.phase("downloading #{version} on #{name}")
          reporter.log("#{name} is on #{before || "an unknown version"}, updating it to #{version}")
          reporter.log("#{name} pulls the files from the panel and checks their signatures before it installs anything")
          busy_deadline = Time.instant + UPGRADE_BUSY_WAIT
          said_busy = false
          loop do
            reporter.check_cancelled!
            remote = Controller.registry.remote?(host_id)
            raise Host::AgentUnavailable.new("#{name} isn't connected") unless remote && remote.online?
            begin
              remote.self_upgrade(version)
              break
            rescue error : Host::Error
              if error.message.to_s.includes?(Protocol::UPGRADE_BUSY)
                reporter.log("#{name} is already installing an update")
                break
              end
              raise error unless error.message.to_s.includes?("still running")
              raise Host::Error.new("#{name} was still busy with other jobs after #{UPGRADE_BUSY_WAIT.total_minutes.to_i} minutes, try again later") if Time.instant > busy_deadline
              unless said_busy
                reporter.log("#{name} is busy with other jobs, waiting for them to finish before it updates: #{error.message}")
                said_busy = true
              end
              sleep 10.seconds
            end
          end
          reporter.log("downloaded and checked. installing now, #{name} restarts the agent and reconnects on its own")
          reporter.phase("waiting for #{name} to come back on #{version}")
          deadline = Time.instant + UPGRADE_WAIT
          loop do
            reporter.check_cancelled!
            current = Hotdish.db.reader.query_one?("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String?)
            if current == version && Controller.registry.remote?(host_id).try(&.online?)
              reporter.log("#{name} is back on #{version} and connected")
              return
            end
            failure = Hotdish.db.reader.query_one?(<<-SQL, "agent:#{name}/%", started, as: String)
              SELECT details FROM audit_log WHERE action = 'agent.upgrade.failed' AND actor LIKE ? AND ts >= ? ORDER BY id DESC LIMIT 1
              SQL
            if failure
              reason = (JSON.parse(failure)["error"]?.try(&.as_s?) rescue nil) || "no reason given"
              raise Host::Error.new("the update failed on #{name}: #{reason}")
            end
            break if Time.instant > deadline
            sleep 3.seconds
          end
          raise Host::Error.new("#{name} hasn't come back on #{version} after #{UPGRADE_WAIT.total_minutes.to_i} minutes. On #{name}, run: journalctl -u hotdish -n 50")
        end
      end
    end
  end
end
