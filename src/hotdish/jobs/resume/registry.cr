module Hotdish
  module Jobs
    module Resume
      class Registry
        property fallback : Proc(Job, Nil) = ->(job : Job) { Jobs.finish(job.id, "failed", INTERRUPTED); nil }

        @handlers = {} of String => Handler
        @held = Set(Int64).new
        @mutex = Mutex.new

        def register(kind : String, handler : Handler) : Nil
          @mutex.synchronize { @handlers[kind] = handler }
        end

        def unregister(kind : String) : Nil
          @mutex.synchronize { @handlers.delete(kind) }
        end

        def handler?(kind : String) : Handler?
          @mutex.synchronize { @handlers[kind]? }
        end

        def holding?(job_id : Int64?) : Bool
          return false unless job_id
          @mutex.synchronize { @held.includes?(job_id) }
        end

        def held : Array(Int64)
          @mutex.synchronize { @held.to_a }
        end

        def hold(job_id : Int64) : Nil
          @mutex.synchronize { @held << job_id }
        end

        def release(job_id : Int64) : Nil
          @mutex.synchronize { @held.delete(job_id) }
        end

        def reset! : Nil
          @mutex.synchronize do
            @handlers.clear
            @held.clear
          end
          @fallback = ->(job : Job) { Jobs.finish(job.id, "failed", INTERRUPTED); nil }
        end
      end
    end
  end
end
