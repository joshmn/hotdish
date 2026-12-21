require "http/client"
require "openssl"
require "../shell"
require "../jobs/reporter"
require "../host/types"
require "./error"
require "./client"

module Hotdish
  module S3
    class UrlReader
      ATTEMPTS = 5
      BUFFER   = 1024 * 1024

      class Transient < ::Exception
      end

      getter urls : HostTypes::RestoreUrls

      def initialize(@urls : HostTypes::RestoreUrls, @prefix : String, @read_timeout : Time::Span = 5.minutes, @clock : Proc(Int64) = -> { Time.utc.to_unix })
        @secrets = @urls.secrets
      end

      def style : String
        "download links"
      end

      def redact(text : String) : String
        Shell.redact(text, @secrets)
      end

      def head(key : String) : Int64?
        name, uri = locate(key)
        attempt(name) do
          open(uri, {"Range" => "bytes=0-0"}) do |response|
            return nil if response.status_code == 404
            return 0_i64 if response.status_code == 416
            check!(name, response)
            total_size(response) || raise Error.new("the bucket didn't say how big #{name} is")
          end
        end
      end

      def get(key : String, limit : Int64 = 16_i64 * 1024 * 1024) : String
        name, uri = locate(key)
        attempt(name) do
          open(uri) do |response|
            raise Error.new("#{name} isn't in the bucket") if response.status_code == 404
            check!(name, response)
            size = response.headers["Content-Length"]?.try(&.to_i64?)
            raise Error.new("#{name} is #{size} bytes, over the #{limit} byte limit for reading it") if size && size > limit
            memory = IO::Memory.new
            copied = IO.copy(response.body_io, memory, limit + 1)
            raise Error.new("#{name} is over the #{limit} byte limit for reading it") if copied > limit
            memory.to_s
          end
        end
      end

      def download_stream(key : String, io : IO, cancel : Proc(Nil)? = nil, & : Int64, Int64? ->) : Int64
        name, uri = locate(key)
        done = 0_i64
        expected = nil.as(Int64?)
        failures = 0
        limit = RateLimit.new(urls.download_kib, cancel)
        loop do
          cancel.try &.call
          before = done
          begin
            headers = done > 0 ? {"Range" => "bytes=#{done}-"} : {} of String => String
            open(uri, headers) do |response|
              raise Error.new("#{name} isn't in the bucket") if response.status_code == 404
              check!(name, response)
              if done > 0
                range = response.headers["Content-Range"]?
                unless response.status_code == 206 && range && range.starts_with?("bytes #{done}-")
                  raise Error.new("the bucket ignored the range request for #{name}")
                end
              end
              expected ||= total_size(response)
              body = response.body_io
              buffer = Bytes.new({BUFFER, limit.chunk_size}.min)
              while (read = body.read(buffer)) > 0
                cancel.try &.call
                begin
                  limit.consume(read)
                  io.write(buffer[0, read])
                rescue ex : IO::Error
                  raise Error.new("couldn't pass the downloaded data to the next stage: #{ex.message}")
                end
                done += read
                yield done, expected
              end
            end
            total = expected
            break if total.nil? || done >= total
            raise IO::EOFError.new("the bucket closed the download at #{done} of #{total} bytes")
          rescue ex : Transient | IO::Error | Socket::Error | OpenSSL::Error
            failures = 0 if done > before
            raise Error.new(describe(name, ex)) if failures >= ATTEMPTS - 1
            failures += 1
            nap(failures)
          rescue ex : Error | Jobs::Cancelled
            raise ex
          rescue ex
            raise Error.new(describe(name, ex))
          end
        end
        done
      end

      private def locate(key : String) : {String, URI}
        raise Error.new("#{key} isn't part of this backup's download links") unless key.starts_with?(@prefix)
        name = key[@prefix.size..]
        url = @urls.objects[name]? || raise Error.new("the panel didn't send a download link for #{name}")
        {name, URI.parse(url)}
      end

      private def attempt(name : String, &)
        tries = 0
        loop do
          begin
            return yield
          rescue ex : Transient | IO::Error | Socket::Error | OpenSSL::Error
            tries += 1
            raise Error.new(describe(name, ex)) if tries >= ATTEMPTS
            nap(tries)
          rescue ex : Error | Jobs::Cancelled
            raise ex
          rescue ex
            raise Error.new(describe(name, ex))
          end
        end
      end

      private def open(uri : URI, headers : Hash(String, String) = {} of String => String, &)
        client = if uri.scheme == "hotdish"
                   connector = Hotdish.application.agent.connector || raise Error.new("the agent has no connection to the panel")
                   host, port = Remote::TLS.parse_url(connector.current_url)
                   HTTP::Client.new(host, port, tls: connector.context)
                 else
                   HTTP::Client.new(uri)
                 end
        client.connect_timeout = 30.seconds
        client.read_timeout = @read_timeout
        client.compress = false
        request_headers = HTTP::Headers{"Connection" => "close"}
        headers.each { |header, value| request_headers[header] = value }
        begin
          client.get(uri.request_target, request_headers) { |response| yield response }
        ensure
          client.close
        end
      end

      private def check!(name : String, response : HTTP::Client::Response) : Nil
        status = response.status_code
        return if status == 200 || status == 206
        if status == 403
          raise Expired.new if expired?(snippet(response))
          raise Error.new("the bucket rejected the download link for #{name} (403)")
        end
        raise Transient.new("the bucket returned #{status} for #{name}") if status >= 500 || status == 429 || status == 408
        raise Error.new("the bucket returned #{status} for #{name}")
      end

      private def expired?(body : String) : Bool
        body.downcase.includes?("expired") || @clock.call >= @urls.expires_at
      end

      private def snippet(response : HTTP::Client::Response) : String
        memory = IO::Memory.new
        IO.copy(response.body_io, memory, 4096)
        memory.to_s
      rescue
        ""
      end

      private def total_size(response : HTTP::Client::Response) : Int64?
        if response.status_code == 206
          response.headers["Content-Range"]?.try { |range| range.split('/').last?.try(&.to_i64?) }
        else
          response.headers["Content-Length"]?.try(&.to_i64?)
        end
      end

      private def describe(name : String, ex : ::Exception) : String
        redact("couldn't download #{name}: #{ex.message.presence || ex.class.name}")
      end

      private def nap(attempt : Int32) : Nil
        delay = Client.backoff * (2 ** (attempt - 1))
        sleep([delay, 30.seconds].min)
      end
    end
  end
end
