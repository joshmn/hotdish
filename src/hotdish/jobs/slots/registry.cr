module Hotdish
  module Jobs
    module Slots
      class Registry
        @rebuilds = {} of String => Rebuild
        @mutex = Mutex.new

        def register(kind : String, &rebuild : Job -> Proc(DatabaseReporter, Nil)) : Nil
          @rebuilds[kind] = rebuild
        end

        def unregister(kind : String) : Nil
          @rebuilds.delete(kind)
        end

        def rebuild?(kind : String) : Rebuild?
          @rebuilds[kind]?
        end

        def synchronize(& : -> T) : T forall T
          @mutex.synchronize { yield }
        end
      end
    end
  end
end
