require "http/server/handler"
require "./head_output"

module Hotdish
  module Web
    class HeadHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        context.response.output = HeadOutput.new(context) if context.request.request_line_method == "HEAD"
        call_next(context)
      end
    end
  end
end
