require "http/client"
require "json"
require "./monitoring"

module Hotdish
  module Monitoring
    module Webhook
      class Error < Monitoring::Error
      end

      FORMATS = %w(slack discord ntfy generic)

      record Request, headers : HTTP::Headers, body : String

      def self.build(format : String, notification : Notification) : Request
        headers = HTTP::Headers{"Content-Type" => "application/json"}
        case format
        when "slack"
          Request.new(headers, {text: notification.text}.to_json)
        when "discord"
          Request.new(headers, {content: notification.text}.to_json)
        when "ntfy"
          headers = HTTP::Headers{
            "Content-Type" => "text/plain",
            "Title"        => notification.headline,
            "Priority"     => notification.priority,
            "Tags"         => notification.tags,
          }
          Request.new(headers, notification.body)
        when "generic"
          Request.new(headers, notification.generic_json)
        else
          raise Error.new("unknown webhook format #{format}")
        end
      end

      def self.valid_url?(url : String) : Bool
        uri = URI.parse(url.strip)
        !!(uri.host && uri.scheme.in?("http", "https"))
      rescue URI::Error
        false
      end

      def self.post(url : String, request : Request, timeout : Time::Span = 10.seconds) : Int32
        uri = URI.parse(url.strip)
        raise Error.new("the webhook URL has to start with http:// or https://") unless valid_url?(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = timeout
        client.read_timeout = timeout
        client.write_timeout = timeout
        begin
          response = client.post(uri.request_target, headers: request.headers, body: request.body)
          raise Error.new("the webhook answered #{response.status_code}") unless response.status_code < 300
          response.status_code
        rescue error : Error
          raise error
        rescue error
          raise Error.new("the webhook request failed: #{error.message}")
        ensure
          client.close
        end
      end

      def self.deliver(format : String, url : String, notification : Notification) : Int32
        post(url, build(format, notification))
      end
    end
  end
end
