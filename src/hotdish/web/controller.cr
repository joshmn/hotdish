require "./presenters/application_layout"
require "./presenters/public_layout"
require "./framework"
require "./helpers"

module Hotdish
  module Web
    abstract class Controller < Amber::Controller::Base
      include Helpers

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
