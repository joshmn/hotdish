require "./resume/registry"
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

      def self.fallback : Proc(Job, Nil)
        Hotdish.application.resumers.fallback
      end

      def self.fallback=(handler : Proc(Job, Nil)) : Proc(Job, Nil)
        Hotdish.application.resumers.fallback = handler
      end

      def self.register(kind : String, handler : Handler) : Nil
        Hotdish.application.resumers.register(kind, handler)
      end

      def self.unregister(kind : String) : Nil
        Hotdish.application.resumers.unregister(kind)
      end

      def self.handler?(kind : String) : Handler?
        Hotdish.application.resumers.handler?(kind)
      end

      def self.holding?(job_id : Int64?) : Bool
        Hotdish.application.resumers.holding?(job_id)
      end

      def self.held : Array(Int64)
        Hotdish.application.resumers.held
      end

      def self.hold(job_id : Int64) : Nil
        Hotdish.application.resumers.hold(job_id)
      end

      def self.release(job_id : Int64) : Nil
        Hotdish.application.resumers.release(job_id)
      end

      def self.reset! : Nil
        Hotdish.application.resumers.reset!
      end
    end
  end
end
