require "http/server"
require "xml"
require "digest/md5"

class FakeS3
  getter objects = {} of String => Bytes
  getter uploads = {} of String => Hash(Int32, Bytes)
  getter upload_keys = {} of String => String
  getter aborted = [] of String
  getter completed = [] of String
  getter requests = [] of String
  getter hosts = [] of String
  property fail_part : Int32? = nil
  property require_auth : Bool = true
  property virtual_host : Bool = false
  getter bucket : String
  @server : HTTP::Server
  @port : Int32 = 0

  def initialize(@bucket : String = "bkt")
    @server = HTTP::Server.new { |context| handle(context) }
    address = @server.bind_tcp("127.0.0.1", 0)
    @port = address.port
    spawn { @server.listen }
    Fiber.yield
  end

  def endpoint : String
    "http://127.0.0.1:#{@port}"
  end

  def close : Nil
    @server.close
  end

  def target(prefix : String = "hotdish", path_style : Bool = true) : Hotdish::HostTypes::S3Target
    Hotdish::HostTypes::S3Target.new(endpoint, "us-east-1", @bucket, prefix, "AKIATEST", "secret", path_style)
  end

  private def handle(context : HTTP::Server::Context) : Nil
    request = context.request
    response = context.response
    @hosts << (request.headers["Host"]? || "")
    @requests << "#{request.method} #{request.resource}"
    if @require_auth && !request.headers["Authorization"]?.try(&.starts_with?("AWS4-HMAC-SHA256"))
      return error(response, 403, "AccessDenied", "missing signature")
    end
    path = request.path
    prefix = "/#{@bucket}"
    key = if @virtual_host
            URI.decode(path.lstrip('/'))
          else
            unless path == prefix || path.starts_with?("#{prefix}/")
              return error(response, 404, "NoSuchBucket", "no such bucket")
            end
            URI.decode(path[prefix.size..].lstrip('/'))
          end
    params = request.query_params
    case request.method
    when "PUT"
      body = request.body.try(&.getb_to_end) || Bytes.empty
      if upload_id = params["uploadId"]?
        number = params["partNumber"].to_i
        if number == @fail_part
          return error(response, 500, "InternalError", "injected failure")
        end
        return error(response, 404, "NoSuchUpload", "no upload") unless @uploads.has_key?(upload_id)
        @uploads[upload_id][number] = body
        response.headers["ETag"] = %("#{Digest::MD5.hexdigest(body)}")
      else
        @objects[key] = body
        response.headers["ETag"] = %("#{Digest::MD5.hexdigest(body)}")
      end
    when "POST"
      if params.has_key?("uploads")
        id = Random::Secure.hex(8)
        @uploads[id] = {} of Int32 => Bytes
        @upload_keys[id] = key
        response.content_type = "application/xml"
        response.print %(<?xml version="1.0"?><InitiateMultipartUploadResult><Bucket>#{@bucket}</Bucket><Key>#{key}</Key><UploadId>#{id}</UploadId></InitiateMultipartUploadResult>)
      elsif id = params["uploadId"]?
        parts = @uploads[id]?
        return error(response, 404, "NoSuchUpload", "no upload") unless parts
        request.body.try(&.gets_to_end)
        io = IO::Memory.new
        parts.keys.sort.each { |number| io.write(parts[number]) }
        @objects[key] = io.to_slice.dup
        @uploads.delete(id)
        @completed << id
        response.content_type = "application/xml"
        response.print %(<?xml version="1.0"?><CompleteMultipartUploadResult><Location>#{endpoint}/#{@bucket}/#{key}</Location><Bucket>#{@bucket}</Bucket><Key>#{key}</Key><ETag>"abc"</ETag></CompleteMultipartUploadResult>)
      else
        error(response, 400, "InvalidRequest", "unsupported post")
      end
    when "DELETE"
      if id = params["uploadId"]?
        @uploads.delete(id)
        @aborted << id
      else
        @objects.delete(key)
      end
      response.status_code = 204
    when "GET"
      if key.empty?
        list(response, params["prefix"]? || "")
      elsif body = @objects[key]?
        response.content_length = body.size
        response.write(body)
      else
        error(response, 404, "NoSuchKey", "no such key")
      end
    when "HEAD"
      if body = @objects[key]?
        response.content_length = body.size
        response.headers["Last-Modified"] = HTTP.format_time(Time.utc)
        response.headers["ETag"] = %("abc")
      else
        response.status_code = 404
      end
    else
      error(response, 405, "MethodNotAllowed", "no")
    end
  end

  private def list(response : HTTP::Server::Response, prefix : String) : Nil
    keys = @objects.keys.select(&.starts_with?(prefix)).sort
    xml = String.build do |io|
      io << %(<?xml version="1.0"?><ListBucketResult><Name>#{@bucket}</Name><Prefix>#{prefix}</Prefix><KeyCount>#{keys.size}</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>)
      keys.each do |key|
        io << %(<Contents><Key>#{key}</Key><LastModified>2026-01-01T00:00:00.000Z</LastModified><ETag>"abc"</ETag><Size>#{@objects[key].size}</Size></Contents>)
      end
      io << "</ListBucketResult>"
    end
    response.content_type = "application/xml"
    response.print xml
  end

  private def error(response : HTTP::Server::Response, status : Int32, code : String, message : String) : Nil
    response.status_code = status
    response.content_type = "application/xml"
    response.print %(<?xml version="1.0"?><Error><Code>#{code}</Code><Message>#{message}</Message></Error>)
  end
end
