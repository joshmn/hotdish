module Hotdish
  class FakeHost < Host
    class MoveLanes
      @lanes = {} of String => MoveLane
      @mutex = Mutex.new

      def for(token : String) : MoveLane
        @mutex.synchronize { @lanes[token] ||= MoveLane.new }
      end

      def drop(token : String) : Nil
        @mutex.synchronize { @lanes.delete(token) }
      end
    end
  end
end
