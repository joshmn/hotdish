require "kemal"
require "./helpers"

module Hotdish
  module Web
    class Halt < Exception
      getter status : Int32
      getter body : String

      def initialize(@status : Int32, @body : String)
        super(body)
      end
    end

    abstract class Controller
      include Helpers

      protected getter context : HTTP::Server::Context
      delegate request, response, to: context

      def initialize(@context : HTTP::Server::Context)
      end

      def abort!(status : Int32, body : String) : NoReturn
        raise Halt.new(status, body)
      end

      def send_file(path : String, content_type : String, filename : String, disposition : String = "attachment") : String
        response.content_type = content_type
        response.headers["Content-Disposition"] = %(#{disposition}; filename="#{filename.gsub(/["\r\n]/, "")}")
        File.open(path) do |file|
          response.content_length = file.size
          IO.copy(file, response) unless request.method == "HEAD"
        end
        ""
      end
    end
  end
end
