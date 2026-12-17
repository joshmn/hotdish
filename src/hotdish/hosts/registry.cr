module Hotdish
  module Hosts
    class Registry
      @hosts = {} of Int64 => Host
      @mutex = Mutex.new

      def register(host : Host) : Host
        @mutex.synchronize { @hosts[host.id] = host }
        host
      end

      def unregister(id : Int64) : Nil
        @mutex.synchronize { @hosts.delete(id) }
      end

      def get(id : Int64) : Host
        @mutex.synchronize { @hosts[id]? } || raise Host::NotFound.new("host #{id} isn't connected")
      end

      def get?(id : Int64) : Host?
        @mutex.synchronize { @hosts[id]? }
      end

      def all : Array(Host)
        @mutex.synchronize { @hosts.values }
      end

      def clear : Nil
        @mutex.synchronize { @hosts.clear }
      end
    end
  end
end
