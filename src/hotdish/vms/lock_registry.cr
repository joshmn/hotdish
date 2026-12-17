module Hotdish
  module VMs
    class LockRegistry
      @counts = {} of String => Int32
      @mutex = Mutex.new

      def try_hold(host_id : Int64, name : String) : Bool
        key = key_for(host_id, name)
        @mutex.synchronize do
          next false if (@counts[key]? || 0) > 0
          @counts[key] = 1
          true
        end
      end

      def claim(host_id : Int64, name : String) : Nil
        key = key_for(host_id, name)
        @mutex.synchronize { @counts[key] = (@counts[key]? || 0) + 1 }
      end

      def release(host_id : Int64, name : String) : Nil
        key = key_for(host_id, name)
        @mutex.synchronize do
          remaining = (@counts[key]? || 0) - 1
          remaining > 0 ? (@counts[key] = remaining) : @counts.delete(key)
        end
      end

      def busy?(host_id : Int64, name : String) : Bool
        @mutex.synchronize { (@counts[key_for(host_id, name)]? || 0) > 0 }
      end

      def reset! : Nil
        @mutex.synchronize { @counts.clear }
      end

      private def key_for(host_id : Int64, name : String) : String
        "#{host_id}/#{name}"
      end
    end
  end
end
