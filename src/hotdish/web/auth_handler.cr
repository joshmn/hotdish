module Hotdish
  module Web
    class AuthHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        call_next(context)
      end
    end

    class CsrfHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        call_next(context)
      end
    end
  end
end
