require "http/client"
require "json"
require "uri"

module Hotdish
  module Tailscale
    class Error < Exception
    end

    record Device, id : String, hostname : String, addresses : Array(String), online : Bool, last_seen : String?, tags : Array(String) = [] of String

    class Client
      Log = ::Log.for("tailscale")

      DEFAULT_BASE_URL = "https://api.tailscale.com"
      TOKEN_MARGIN     = 60.seconds
      KEY_LIFETIME     = 86400
      ONLINE_WINDOW    = 5.minutes

      getter tailnet : String
      getter base_url : String

      @access_token : String? = nil
      @token_expires_at : Time = Time.utc
      @mutex = Mutex.new

      def initialize(@client_id : String, @client_secret : String, @tailnet : String = "-", @base_url : String = DEFAULT_BASE_URL, @connect_timeout : Time::Span = 5.seconds, @read_timeout : Time::Span = 15.seconds)
      end

      def access_token : String
        @mutex.synchronize do
          token = @access_token
          return token if token && Time.utc < @token_expires_at - TOKEN_MARGIN
          fetch_token
        end
      end

      def forget_token : Nil
        @mutex.synchronize { @access_token = nil }
      end

      def devices : Array(Device)
        response = request("GET", "/api/v2/tailnet/#{tailnet_segment}/devices?fields=all")
        parsed = JSON.parse(response.body)
        (parsed["devices"]?.try(&.as_a?) || [] of JSON::Any).map { |entry| device_from(entry) }
      rescue JSON::ParseException
        raise Error.new("the Tailscale API returned a device list Hot Dish couldn't read")
      end

      def find_by_hostname(name : String) : Device?
        wanted = name.downcase
        allowed = Settings.list("tailscale.tags")
        matches = devices.select { |device| device.hostname.downcase == wanted && device.tags.any? { |tag| allowed.includes?(tag) } }
        matches.sort_by { |device| {device.online ? 0 : 1, -seen_at(device)} }.first?
      end

      def delete_device(id : String) : Nil
        raise Error.new("a device id is required") if id.empty?
        request("DELETE", "/api/v2/device/#{URI.encode_path_segment(id)}", ignore_status: [404])
        Log.info { "deleted tailscale device #{id}" }
      end

      def mint_auth_key(tags : Array(String), description : String) : String
        raise Error.new("at least one tag is required to mint an auth key") if tags.empty?
        label = description.gsub(/[^A-Za-z0-9 -]/, "")[0, 50]
        body = {
          capabilities: {
            devices: {
              create: {
                reusable:      false,
                ephemeral:     false,
                preauthorized: true,
                tags:          tags,
              },
            },
          },
          expirySeconds: KEY_LIFETIME,
          description:   label,
        }.to_json
        response = request("POST", "/api/v2/tailnet/#{tailnet_segment}/keys", body: body)
        key = JSON.parse(response.body)["key"]?.try(&.as_s?)
        raise Error.new("the Tailscale API didn't return an auth key") if key.nil? || key.empty?
        Log.info { "minted a single-use auth key for #{label}" }
        key
      rescue JSON::ParseException
        raise Error.new("the Tailscale API returned a key response Hot Dish couldn't read")
      end

      private def seen_at(device : Device) : Int64
        stamp = device.last_seen
        stamp ? Time.parse_rfc3339(stamp).to_unix : 0_i64
      rescue Time::Format::Error
        0_i64
      end

      private def tailnet_segment : String
        URI.encode_path_segment(tailnet.empty? ? "-" : tailnet)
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

      private def request(method : String, path : String, body : String? = nil, ignore_status : Array(Int32) = [] of Int32) : HTTP::Client::Response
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

      private def device_from(entry : JSON::Any) : Device
        last_seen = entry["lastSeen"]?.try(&.as_s?)
        connected = entry["connectedToControl"]?.try(&.as_bool?)
        online = if !connected.nil?
                   connected
                 elsif last_seen
                   parsed = Time.parse_rfc3339(last_seen) rescue nil
                   parsed ? Time.utc - parsed < ONLINE_WINDOW : false
                 else
                   false
                 end
        Device.new(
          id: entry["id"]?.try(&.as_s?) || entry["nodeId"]?.try(&.as_s?) || "",
          hostname: entry["hostname"]?.try(&.as_s?) || entry["name"]?.try(&.as_s?) || "",
          addresses: entry["addresses"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String,
          online: online,
          last_seen: last_seen,
          tags: entry["tags"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        )
      end
    end
  end
end
