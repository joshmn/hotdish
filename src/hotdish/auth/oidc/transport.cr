require "http/client"
require "io/sized"

module Hotdish
  module Auth
    module OIDC
      class Transport
        MAX_RESPONSE_BYTES = 1024 * 1024

        def request(method : String, url : String, headers : HTTP::Headers = HTTP::Headers.new, body : String? = nil) : String
          raise Error.new("the identity provider endpoint must use HTTPS") unless Configuration.https_url?(url)
          uri = URI.parse(url)
          client = HTTP::Client.new(uri)
          client.connect_timeout = 5.seconds
          client.read_timeout = 10.seconds
          client.write_timeout = 10.seconds
          client.exec(method, uri.request_target, headers, body) do |response|
            raise Error.new("the identity provider request failed") unless response.status_code == 200
            data = IO::Sized.new(response.body_io, MAX_RESPONSE_BYTES + 1).gets_to_end
            raise Error.new("the identity provider response is too large") if data.bytesize > MAX_RESPONSE_BYTES
            data
          end
        rescue IO::Error | OpenSSL::Error
          raise Error.new("couldn't reach the identity provider")
        ensure
          client.try(&.close)
        end
      end
    end
  end
end
