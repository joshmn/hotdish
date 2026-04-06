require "./remote"
require "./remote_host"
require "./controller"

module Hotdish
  module Remote
    module Move
      MOVED   = "moved"
      UPDATE  = "update"
      OFFLINE = "offline"
      FAILED  = "failed"

      TELL_TIMEOUT = 10.seconds

      record Outcome, host_id : Int64, name : String, state : String, message : String

      def self.url_for(text : String) : String
        port = begin
          Remote.split_address(Remote.listen_address)[1]
        rescue Error
          DEFAULT_PORT
        end
        Remote.public_url_for(text, port)
      end

      def self.command(url : String) : String
        "sudo hotdish agent repoint #{url}"
      end

      def self.run(text : String, actor : Audit::Actor, registry : SessionRegistry = Controller.registry) : {String, Array(Outcome)}
        url = url_for(text)
        Remote.remember_public_name(url)
        Settings.set("agent.public_url", url)
        outcomes = push(url, registry)
        counts = {MOVED, UPDATE, OFFLINE, FAILED}.to_h { |state| {state, outcomes.count { |outcome| outcome.state == state }.to_s} }
        Audit.record("panel.move", actor, target: url, details: counts)
        {url, outcomes}
      end

      def self.push(url : String, registry : SessionRegistry = Controller.registry) : Array(Outcome)
        hosts = Hotdish.db.reader.query_all("SELECT id, name FROM hosts WHERE kind = 'remote' ORDER BY id", as: {Int64, String})
        results = Channel(Outcome).new(hosts.size)
        hosts.each do |(id, name)|
          spawn(name: "panel-move-#{id}") { results.send(tell(id, name, url, registry)) }
        end
        names = hosts.to_h
        outcomes = [] of Outcome
        deadline = Time.instant + TELL_TIMEOUT
        while outcomes.size < hosts.size
          remaining = deadline - Time.instant
          break if remaining <= Time::Span.zero
          select
          when outcome = results.receive
            outcomes << outcome
          when timeout(remaining)
            break
          end
        end
        answered = outcomes.map(&.host_id).to_set
        names.each do |id, name|
          next if answered.includes?(id)
          outcomes << Outcome.new(id, name, FAILED, "#{name} didn't answer within #{TELL_TIMEOUT.total_seconds.to_i} seconds. It may still take the new address. To be sure, run this on #{name} once the panel has moved:")
        end
        outcomes.sort_by(&.name)
      end

      def self.tell(id : Int64, name : String, url : String, registry : SessionRegistry) : Outcome
        remote = registry.remote?(id)
        unless remote && remote.online?
          return Outcome.new(id, name, OFFLINE, "#{name} isn't connected, so it wasn't told. Run this on #{name} once the panel has moved:")
        end
        result = remote.set_panel_url(url)
        Outcome.new(id, name, MOVED, "#{name} dials #{result.url} from now on, and falls back to the old address if that doesn't answer.")
      rescue error : RemoteHost::OutdatedAgent
        Outcome.new(id, name, UPDATE, "#{name} runs an older agent that can't be told. Press Upgrade agent under Agent on its Maintenance tab, then press Tell hosts again.")
      rescue error
        Outcome.new(id, name, FAILED, "#{name} didn't take the new address (#{error.message}). Run this on #{name} once the panel has moved:")
      end
    end
  end
end
