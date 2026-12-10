require "../helpers"

module Hotdish
  module Web
    module Presenters
      record PublicLayout, flashes : Array({String, String}) do
        def self.load(context : HTTP::Server::Context) : self
          new(Web.take_flashes(context))
        end
      end
    end
  end
end
