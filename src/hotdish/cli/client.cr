require "http/client"
require "http/web_socket"
require "json"
require "uri"
require "./errors"

module Hotdish
  module CLI
    class ApiError < Exception
      getter status : Int32

      def initialize(@status : Int32, message : String)
        super(message)
      end
    end

    class ConnectionError < Exception
    end

    class Client
      getter base : URI
      getter token : String

      def initialize(url : String, @token : String, @timeout : Time::Span = 120.seconds)
        @base = Client.parse_url(url)
      end

      def self.parse_url(url : String) : URI
        text = url.strip.rstrip('/')
        raise UsageError.new("start the panel url with http:// or https://, like https://panel.example.ts.net") unless text.includes?("://")
        uri = URI.parse(text)
        raise UsageError.new("#{url} doesn't look like a panel url") unless uri.scheme.in?("http", "https") && uri.host
        uri
      end

      def auth_headers : HTTP::Headers
        headers = HTTP::Headers.new
        headers["Authorization"] = "Bearer #{@token}"
        headers["User-Agent"] = "hotdish-cli"
        headers
      end

      def get(path : String, query : Hash(String, String)? = nil) : JSON::Any
        request("GET", path, query, nil)
      end

      def post(path : String, body = nil) : JSON::Any
        request("POST", path, nil, body)
      end

      def patch(path : String, body = nil) : JSON::Any
        request("PATCH", path, nil, body)
      end

      def put_bytes(path : String, query : Hash(String, String), bytes : Bytes) : JSON::Any
        target = join(path) + "?#{URI::Params.encode(query)}"
        headers = auth_headers
        headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/octet-stream"
        client = HTTP::Client.new(base)
        client.connect_timeout = 15.seconds
        client.read_timeout = @timeout
        client.write_timeout = 120.seconds
        begin
          interpret(client.exec("PUT", target, headers, bytes))
        rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
          raise ConnectionError.new("couldn't reach #{base}: #{error.message}")
        ensure
          client.close
        end
      end

      def websocket_uri(path : String, query : Hash(String, String)? = nil) : URI
        uri = base.dup
        uri.scheme = base.scheme == "https" ? "wss" : "ws"
        uri.path = join(path)
        uri.query = query ? URI::Params.encode(query) : nil
        uri
      end

      def self.error_message(status : Int32, body : String) : String
        parsed = begin
          JSON.parse(body)
        rescue JSON::ParseException
          nil
        end
        if parsed
          from_json = parsed["error"]?.try(&.as_s?) || parsed["message"]?.try(&.as_s?)
          return from_json if from_json && !from_json.empty?
          errors = parsed["errors"]?.try(&.as_a?)
          return errors.map(&.to_s).join(", ") if errors && !errors.empty?
        end
        return "the panel didn't accept the token, run hotdish login again" if status == 401
        return "this token can't do that (it may be read-only)" if status == 403
        text = body.strip
        text.empty? || text.starts_with?("<") ? "the panel answered with http status #{status}" : text.lines.first.strip
      end

      private def join(path : String) : String
        prefix = base.path.rstrip('/')
        "#{prefix}#{path}"
      end

      private def request(method : String, path : String, query : Hash(String, String)?, body) : JSON::Any
        target = join(path)
        target += "?#{URI::Params.encode(query)}" if query && !query.empty?
        headers = auth_headers
        headers["Accept"] = "application/json"
        payload = nil
        if body
          headers["Content-Type"] = "application/json"
          payload = body.to_json
        end
        client = HTTP::Client.new(base)
        client.connect_timeout = 15.seconds
        client.read_timeout = @timeout
        client.write_timeout = 30.seconds
        begin
          response = client.exec(method, target, headers, payload)
          interpret(response)
        rescue error : IO::Error | Socket::Error | OpenSSL::SSL::Error
          raise ConnectionError.new("couldn't reach #{base}: #{error.message}")
        ensure
          client.close
        end
      end

      private def interpret(response : HTTP::Client::Response) : JSON::Any
        status = response.status_code
        begin
          decode(response, status)
        rescue JSON::ParseException
          raise ApiError.new(status, "the panel answered with something that isn't json, check the panel url")
        end
      end

      private def decode(response : HTTP::Client::Response, status : Int32) : JSON::Any
        if status >= 300 && status < 400
          raise ApiError.new(status, "the panel redirected to #{response.headers["Location"]?}, check the panel url and token")
        end
        raise ApiError.new(status, Client.error_message(status, response.body)) unless status < 300
        text = response.body
        return JSON::Any.new({} of String => JSON::Any) if text.strip.empty?
        JSON.parse(text)
      end
    end
  end
end
