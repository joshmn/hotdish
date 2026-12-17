module Hotdish
  class Application
    class Agent
      def start(config : Config) : Nil
        Hotdish.agent_db = Database.new(Paths.agent_database)
        Hotdish.agent_db.migrate!(AGENT_MIGRATIONS)
        spawn(name: "converge") { Converge.run_once }
        begin
          Remote::Agent.run(config)
        rescue error : Remote::Error
          Server::Log.error { error.message.to_s }
          STDERR.puts error.message
          STDERR.puts "run hotdish agent enroll <token> --panel <url> first" if error.message.to_s.includes?("enroll")
          Runtime.stop!
          Hotdish.agent_db?.try(&.close)
          exit 1
        end
      end
    end
  end
end
