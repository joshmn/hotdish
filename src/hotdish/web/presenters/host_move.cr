module Hotdish
  module Web
    module Presenters
      module HostMove
        record Outcome, host_id : Int64, name : String, message : String, tone : String, label : String, update : Bool, command : String?

        def self.rows(outcomes : Array(Remote::Move::Outcome), url : String?) : Array(Outcome)
          command = url.try { |value| Remote::Move.command(value) }
          outcomes.map do |outcome|
            tone, label = case outcome.state
                          when Remote::Move::MOVED   then {"success", "Told"}
                          when Remote::Move::UPDATE  then {"warning", "Needs an update"}
                          when Remote::Move::OFFLINE then {"secondary", "Not connected"}
                          else                            {"danger", "Didn't accept it"}
                          end
            Outcome.new(outcome.host_id, outcome.name, outcome.message, tone, label, outcome.state == Remote::Move::UPDATE, outcome.state == Remote::Move::MOVED ? nil : command)
          end
        end
      end
    end
  end
end
