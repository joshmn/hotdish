require "json"

module Hotdish
  module Jobs
    class Settled < Exception
      def initialize
        super("job already finished")
      end
    end

    module Resume
      INTERRUPTED = "interrupted by restart"

      record Outcome, value : JSON::Any? = nil, error : Exception? = nil do
        def value! : JSON::Any
          if failure = error
            raise failure
          end
          value || JSON::Any.new(nil)
        end
      end

      record Handler,
        methods : Array(String),
        finish : Proc(Job, DatabaseReporter, Outcome, Nil),
        claim : Proc(Job, Nil)? = nil,
        release : Proc(Job, Nil)? = nil,
        lost : Proc(Job, Nil)? = nil

      @@handlers = {} of String => Handler
      @@held = Set(Int64).new
      @@mutex = Mutex.new

      class_property fallback : Proc(Job, Nil) = ->(job : Job) { Jobs.finish(job.id, "failed", INTERRUPTED); nil }

      def self.register(kind : String, handler : Handler) : Nil
        @@mutex.synchronize { @@handlers[kind] = handler }
      end

      def self.unregister(kind : String) : Nil
        @@mutex.synchronize { @@handlers.delete(kind) }
      end

      def self.handler?(kind : String) : Handler?
        @@mutex.synchronize { @@handlers[kind]? }
      end

      def self.holding?(job_id : Int64?) : Bool
        return false unless job_id
        @@mutex.synchronize { @@held.includes?(job_id) }
      end

      def self.held : Array(Int64)
        @@mutex.synchronize { @@held.to_a }
      end

      def self.hold(job_id : Int64) : Nil
        @@mutex.synchronize { @@held << job_id }
      end

      def self.release(job_id : Int64) : Nil
        @@mutex.synchronize { @@held.delete(job_id) }
      end

      def self.reset! : Nil
        @@mutex.synchronize do
          @@handlers.clear
          @@held.clear
        end
        @@fallback = ->(job : Job) { Jobs.finish(job.id, "failed", INTERRUPTED); nil }
      end
    end
  end
end
