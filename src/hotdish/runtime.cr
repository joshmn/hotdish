module Hotdish
  module Runtime
    def self.stopping? : Bool
      Hotdish.application.stopping.get
    end

    def self.stop! : Nil
      Hotdish.application.stopping.set(true)
    end

    def self.reset! : Nil
      Hotdish.application.stopping.set(false)
    end

    def self.every(interval : Time::Span, name : String, &block : ->) : Nil
      every(-> { interval }, name, &block)
    end

    def self.every(interval : Proc(Time::Span), name : String, &block : ->) : Nil
      spawn(name: name) do
        until stopping?
          begin
            block.call
          rescue error
            Log.for(name).error(exception: error) { "#{name} tick failed" }
          end
          sleep pause(interval, name)
        end
      end
    end

    private def self.pause(interval : Proc(Time::Span), name : String) : Time::Span
      interval.call
    rescue error
      Log.for(name).warn(exception: error) { "#{name} couldn't work out its interval, waiting 5 seconds" }
      5.seconds
    end
  end
end
