module Hotdish
  module Tailscale
    class Api
      @access_token : String? = nil
      @token_expires_at : Time = Time.utc
      @mutex = Mutex.new

      def initialize(@client_id : String, @client_secret : String, @base_url : String, @connect_timeout : Time::Span, @read_timeout : Time::Span)
      end

      def access_token : String
        @mutex.synchronize do
          token = @access_token
          return token if token && Time.utc < @token_expires_at - Client::TOKEN_MARGIN
          fetch_token
        end
      end

      def forget_token : Nil
        @mutex.synchronize { @access_token = nil }
      end

      private def fetch_token : String
        form = URI::Params.build do |params|
          params.add "client_id", @client_id
          params.add "client_secret", @client_secret
          params.add "grant_type", "client_credentials"
        end
        headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"}
        response = send("POST", "/api/v2/oauth/token", headers, form)
        unless response.status.success?
          raise Error.new("Tailscale rejected the OAuth client (#{response.status_code}): #{error_message(response)}")
        end
        parsed = JSON.parse(response.body)
        token = parsed["access_token"]?.try(&.as_s?)
        raise Error.new("the Tailscale API didn't return an access token") if token.nil? || token.empty?
        lifetime = parsed["expires_in"]?.try(&.as_i64?) || 3600_i64
        @access_token = token
        @token_expires_at = Time.utc + lifetime.seconds
        token
      rescue JSON::ParseException
        raise Error.new("the Tailscale API returned a token response Hot Dish couldn't read")
      end

      def request(method : String, path : String, body : String? = nil, ignore_status : Array(Int32) = [] of Int32) : HTTP::Client::Response
        2.times do |attempt|
          headers = HTTP::Headers{"Authorization" => "Bearer #{access_token}", "Accept" => "application/json"}
          headers["Content-Type"] = "application/json" if body
          response = send(method, path, headers, body)
          if response.status_code == 401 && attempt == 0
            forget_token
            next
          end
          return response if response.status.success? || ignore_status.includes?(response.status_code)
          raise Error.new("the Tailscale API returned #{response.status_code} for #{method} #{path}: #{error_message(response)}")
        end
        raise Error.new("Tailscale kept rejecting the access token")
      end

      private def send(method : String, path : String, headers : HTTP::Headers, body : String?) : HTTP::Client::Response
        uri = URI.parse(@base_url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = @connect_timeout
        client.read_timeout = @read_timeout
        client.write_timeout = @read_timeout
        begin
          client.exec(method, path, headers, body)
        ensure
          client.close
        end
      rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
        raise Error.new("couldn't reach Tailscale: #{error.message}")
      end

      private def error_message(response : HTTP::Client::Response) : String
        parsed = JSON.parse(response.body)
        parsed["message"]?.try(&.as_s?) || parsed["error_description"]?.try(&.as_s?) || parsed["error"]?.try(&.as_s?) || response.status.description || "error"
      rescue JSON::ParseException
        response.status.description || "error"
      end
    end
  end
end
