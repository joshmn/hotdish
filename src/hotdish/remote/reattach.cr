require "./remote"
require "./protocol"
require "./remote_host"

module Hotdish
  module Remote
    module Reattach
      Log = ::Log.for("remote.reattach")

      class Lost < Exception
      end

      class_property reconnect_window : Time::Span = 30.minutes
      class_property poll : Time::Span = 1.second

      def self.adopt_on_boot : Int32
        adopted = 0
        Jobs.orphaned.each do |job|
          next unless job.status == "running" && remote_host?(job.host_id)
          begin
            adopted += 1 if adopt(job)
          rescue error
            Log.error(exception: error) { "couldn't pick job #{job.id} back up" }
          end
        end
        Log.info { "picking #{adopted} job(s) back up after the restart" } if adopted > 0
        adopted
      end

      def self.adopt(job : Jobs::Job) : Bool
        handler = Jobs::Resume.handler?(job.kind)
        call = Jobs.remote_call(job.id)
        name = host_name(job.host_id)
        reporter = Jobs::DatabaseReporter.new(job.id)
        unless handler
          reporter.log("the panel restarted, and #{job.kind} jobs can't be picked back up, so this one is marked interrupted when #{name} reconnects")
          return false
        end
        unless handler.methods.empty? || (call && handler.methods.includes?(call[1]))
          reporter.log("the panel restarted in the middle of a step it can't pick back up, so this job is marked interrupted when #{name} reconnects")
          return false
        end
        picked = handler.methods.empty? ? nil : call
        Jobs.resume(job, handler) { |resumed| run(job, resumed, handler, picked) }
        true
      end

      def self.run(job : Jobs::Job, reporter : Jobs::DatabaseReporter, handler : Jobs::Resume::Handler, call : {String, String}?) : Nil
        name = host_name(job.host_id)
        reporter.log("the panel restarted, so it's picking this job back up from #{name}")
        outcome = begin
          if call
            await(job, reporter, name, call[0], call[1])
          else
            wait_for_host(job, reporter, name)
            Jobs::Resume::Outcome.new
          end
        rescue lost : Lost
          give_up(job, reporter, handler, lost.message.to_s)
        end
        handler.finish.call(job, reporter, outcome)
      end

      private def self.await(job : Jobs::Job, reporter : Jobs::DatabaseReporter, name : String, call_id : String, method : String) : Jobs::Resume::Outcome
        loop do
          remote = wait_for_host(job, reporter, name)
          begin
            value = remote.resume_call(call_id, method, reporter)
            reporter.log("#{name} finished #{method}")
            return Jobs::Resume::Outcome.new(value)
          rescue error : Connection::CallLost
            raise Lost.new(error.message)
          rescue error : Host::AgentUnavailable
            reporter.log("#{name} dropped off again, waiting for it to reconnect")
          rescue error : Jobs::Cancelled | Host::Error
            return Jobs::Resume::Outcome.new(error: error)
          end
        end
      end

      private def self.wait_for_host(job : Jobs::Job, reporter : Jobs::DatabaseReporter, name : String) : RemoteHost
        deadline = Time.instant + reconnect_window
        said = false
        loop do
          remote = Hosts.get?(job.host_id).as?(RemoteHost)
          return remote if remote && remote.online? && admitted?(job.host_id)
          raise Lost.new("#{name} didn't reconnect within #{describe(reconnect_window)} after the panel restarted") if Time.instant > deadline
          unless said
            reporter.log("waiting for #{name} to reconnect")
            said = true
          end
          sleep poll
        end
      end

      private def self.give_up(job : Jobs::Job, reporter : Jobs::DatabaseReporter, handler : Jobs::Resume::Handler, reason : String) : NoReturn
        reporter.log(reason)
        reporter.log("couldn't pick this job back up, so it's marked interrupted")
        Log.warn { "job #{job.id} couldn't be picked back up: #{reason}" }
        begin
          handler.lost.try(&.call(job))
        rescue error
          Log.error(exception: error) { "cleaning up after job #{job.id} failed" }
        end
        Jobs::Resume.fallback.call(Jobs.find(job.id) || job)
        raise Jobs::Settled.new
      end

      private def self.describe(span : Time::Span) : String
        minutes = span.total_minutes.round.to_i
        if minutes < 1
          seconds = {span.total_seconds.ceil.to_i, 1}.max
          return seconds == 1 ? "1 second" : "#{seconds} seconds"
        end
        minutes == 1 ? "1 minute" : "#{minutes} minutes"
      end

      private def self.admitted?(host_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT status FROM hosts WHERE id = ?", host_id, as: String).in?("catching_up", "online")
      end

      private def self.remote_host?(host_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT kind FROM hosts WHERE id = ?", host_id, as: String) == "remote"
      end

      private def self.host_name(host_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String) || "host #{host_id}"
      end
    end
  end
end
