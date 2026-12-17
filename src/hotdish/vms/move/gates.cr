module Hotdish
  module VMs
    module Move
      class Gates
        @gates = {} of Int64 => Gate
        @mutex = Mutex.new

        def for(host_id : Int64) : Gate
          @mutex.synchronize { @gates[host_id] ||= Gate.new }
        end
      end
    end
  end
end
