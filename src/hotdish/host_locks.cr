module Hotdish
  class HostLocks
    @locks = {} of Int64 => Mutex
    @mutex = Mutex.new

    def initialize(@protection : Mutex::Protection = :checked)
    end

    def for(host_id : Int64) : Mutex
      @mutex.synchronize { @locks[host_id] ||= Mutex.new(@protection) }
    end
  end
end
