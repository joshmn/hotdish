module Hotdish
  module Tailscale
    class ClientCache
      @client : Client?
      @signature : String?
      @mutex = Mutex.new

      def fetch(client_id : String, client_secret : String, tailnet : String) : Client
        signature = "#{client_id}\n#{client_secret}\n#{tailnet}"
        @mutex.synchronize do
          if client = @client
            return client if @signature == signature
          end
          fresh = Client.new(client_id, client_secret, tailnet)
          @signature = signature
          @client = fresh
        end
      end
    end
  end
end
