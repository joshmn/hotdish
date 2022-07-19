require "./atomic_flag"

module Hotdish
  module Runtime
    @@stopping = AtomicFlag.new(false)

    def self.stopping? : Bool
      @@stopping.get
    end

    def self.stop! : Nil
      @@stopping.set(true)
    end

    def self.reset! : Nil
      @@stopping.set(false)
    end

    def self.every(interval : Time::Span, name : String, &block : ->) : Nil
      spawn(name: name) do
        until stopping?
          begin
            block.call
          rescue error
            Log.for(name).error(exception: error) { "#{name} tick failed" }
          end
          sleep interval
        end
      end
    end
  end
end
