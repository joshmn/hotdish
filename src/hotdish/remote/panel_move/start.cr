module Hotdish
  module Remote
    module PanelMove
      class Start
        def initialize(@host_id : Int64, @address : String, @actor : Audit::Actor, @registry : SessionRegistry = Controller.registry)
        end

        def call : Int64
          address = @address
          if problem = Readiness.new.refusal(@host_id, @registry)
            raise Error.new(problem)
          end
          target = Readiness.new.target(@host_id).not_nil!
          text = address.strip
          raise Error.new("Type the address hosts should use to reach the panel on #{target.name}.") if text.empty?
          url = Move.url_for(text)
          Audit.record("panel.move.start", @actor, target: target.name, details: {"url" => url})
          Jobs.enqueue(KIND, host_id: @host_id, actor: @actor, params: {"url" => url, "address" => text}, subject: Jobs::Subject.host(@host_id, target.name)) do |reporter|
            Transfer.new.run(reporter, target, text, url, @actor, @registry)
          end
        end
      end
    end
  end
end
