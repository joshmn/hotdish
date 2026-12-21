require "http/server"
require "xml"
require "digest/md5"
require "base64"
require "digest/sha256"
require "openssl"
require "uri"

class FakeS3
  getter objects = {} of String => Bytes
  getter uploads = {} of String => Hash(Int32, Bytes)
  getter upload_keys = {} of String => String
  getter aborted = [] of String
  getter completed = [] of String
  getter requests = [] of String
  getter hosts = [] of String
  getter credentials = [] of String
  getter simultaneous_puts = 0
  @active_puts = 0
  property fail_part : Int32? = nil
  property fail_next : Int32 = 0
  property flaky_part : Int32? = nil
  property flaky_times : Int32 = 0
  property fail_get_times : Int32 = 0
  property fail_status : Int32 = 503
  property reset_get_after : Int64? = nil
  property corrupt_etag : Bool = false
  property ignore_range : Bool = false
  property require_auth : Bool = true
  property virtual_host : Bool = false
  property clock_offset : Time::Span = Time::Span.zero
  property expire_after : Int32? = nil
  getter presigned = [] of String
  getter keys = {"AKIATEST" => "secret"}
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
    request.headers["Authorization"]?.try { |header| header[/Credential=([^\/]+)\//, 1]?.try { |key| @credentials << key } }
    @requests << "#{request.method} #{request.resource}"
    if request.query_params.has_key?("X-Amz-Signature")
      @presigned << "#{request.method} #{request.path}"
      if problem = FakeS3.presign_problem(request.method, request.headers["Host"]? || "", request.path, request.query || "", @keys, Time.utc + @clock_offset)
        return error(response, 403, problem[0], problem[1])
      end
      if (allowed = @expire_after) && @presigned.size > allowed
        return error(response, 403, "AccessDenied", "Request has expired")
      end
      request.query_params["X-Amz-Credential"]?.try { |credential| @credentials << credential.split('/').first }
    elsif @require_auth && !request.headers["Authorization"]?.try(&.starts_with?("AWS4-HMAC-SHA256"))
      return error(response, 403, "AccessDenied", "missing signature")
    end
    if @fail_next > 0 && !request.query_params.has_key?("uploads")
      @fail_next -= 1
      return error(response, @fail_status, "SlowDown", "injected")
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
      @active_puts += 1
      @simultaneous_puts = {@simultaneous_puts, @active_puts}.max
      body = begin
        request.body.try(&.getb_to_end) || Bytes.empty
      ensure
        @active_puts -= 1
      end
      if sent = request.headers["Content-MD5"]?
        unless Base64.strict_encode(Digest::MD5.digest(body)) == sent
          return error(response, 400, "BadDigest", "content md5 mismatch")
        end
      end
      if upload_id = params["uploadId"]?
        number = params["partNumber"].to_i
        if number == @flaky_part && @flaky_times > 0
          @flaky_times -= 1
          return error(response, 503, "SlowDown", "flaky part")
        end
        if number == @fail_part
          return error(response, 500, "InternalError", "injected failure")
        end
        return error(response, 404, "NoSuchUpload", "no upload") unless @uploads.has_key?(upload_id)
        @uploads[upload_id][number] = body
        response.headers["ETag"] = etag(body)
      else
        @objects[key] = body
        response.headers["ETag"] = etag(body)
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
      if key.empty? && params.has_key?("uploads")
        list_uploads(response, params["prefix"]? || "")
      elsif key.empty?
        list(response, params["prefix"]? || "")
      elsif body = @objects[key]?
        if @fail_get_times > 0
          @fail_get_times -= 1
          return error(response, 503, "SlowDown", "flaky get")
        end
        serve(request, response, body)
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

  private def etag(body : Bytes) : String
    @corrupt_etag ? %("#{"0" * 32}") : %("#{Digest::MD5.hexdigest(body)}")
  end

  private def serve(request : HTTP::Request, response : HTTP::Server::Response, body : Bytes) : Nil
    from = 0
    if !@ignore_range && (range = request.headers["Range"]?) && (match = range.match(/\Abytes=(\d+)-\z/))
      from = match[1].to_i
      response.status_code = 206
      response.headers["Content-Range"] = "bytes #{from}-#{body.size - 1}/#{body.size}"
    end
    slice = body[from..]
    response.content_length = slice.size
    if limit = @reset_get_after
      @reset_get_after = nil
      response.write(slice[0, {limit, slice.size.to_i64}.min])
      response.flush
      raise "injected connection reset"
    end
    response.write(slice)
  end

  private def list_uploads(response : HTTP::Server::Response, prefix : String) : Nil
    xml = String.build do |io|
      io << %(<?xml version="1.0"?><ListMultipartUploadsResult><Bucket>#{@bucket}</Bucket><IsTruncated>false</IsTruncated>)
      @upload_keys.each do |id, key|
        next unless key.starts_with?(prefix) && @uploads.has_key?(id)
        io << %(<Upload><Key>#{key}</Key><UploadId>#{id}</UploadId></Upload>)
      end
      io << "</ListMultipartUploadsResult>"
    end
    response.content_type = "application/xml"
    response.print xml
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

  def self.presign_problem(method : String, host : String, path : String, query : String, keys : Hash(String, String), now : Time) : {String, String}?
    params = URI::Params.parse(query)
    signature = params["X-Amz-Signature"]? || return {"AccessDenied", "no signature"}
    return {"AuthorizationQueryParametersError", "wrong algorithm"} unless params["X-Amz-Algorithm"]? == "AWS4-HMAC-SHA256"
    credential = params["X-Amz-Credential"]? || return {"AuthorizationQueryParametersError", "no credential"}
    key_id, date, region, service, terminal = credential.split('/', 5)
    return {"AuthorizationQueryParametersError", "bad credential scope"} unless service == "s3" && terminal == "aws4_request"
    secret = keys[key_id]? || return {"InvalidAccessKeyId", "unknown access key"}
    amz_date = params["X-Amz-Date"]? || return {"AuthorizationQueryParametersError", "no date"}
    signed_at = Time.parse_utc(amz_date, "%Y%m%dT%H%M%SZ")
    return {"AuthorizationQueryParametersError", "date and scope disagree"} unless amz_date.starts_with?(date)
    expires = params["X-Amz-Expires"]?.try(&.to_i?) || return {"AuthorizationQueryParametersError", "no expiry"}
    return {"AuthorizationQueryParametersError", "expiry over 7 days"} if expires > 604_800
    return {"AccessDenied", "Request has expired"} if now > signed_at + expires.seconds
    signed_headers = params["X-Amz-SignedHeaders"]? || return {"AuthorizationQueryParametersError", "no signed headers"}
    return {"AuthorizationQueryParametersError", "only host may be signed here"} unless signed_headers == "host"
    pairs = [] of {String, String}
    params.each { |name, value| pairs << {aws_encode(name), aws_encode(value)} unless name == "X-Amz-Signature" }
    canonical_query = pairs.sort.map { |(name, value)| "#{name}=#{value}" }.join("&")
    canonical = [method, aws_encode(URI.decode(path), keep_slash: true), canonical_query, "host:#{host.strip}\n", signed_headers, "UNSIGNED-PAYLOAD"].join("\n")
    scope = "#{date}/#{region}/#{service}/aws4_request"
    to_sign = ["AWS4-HMAC-SHA256", amz_date, scope, Digest::SHA256.hexdigest(canonical)].join("\n")
    signing = OpenSSL::HMAC.digest(:sha256, "AWS4#{secret}", date)
    signing = OpenSSL::HMAC.digest(:sha256, signing, region)
    signing = OpenSSL::HMAC.digest(:sha256, signing, service)
    signing = OpenSSL::HMAC.digest(:sha256, signing, "aws4_request")
    expected = OpenSSL::HMAC.hexdigest(:sha256, signing, to_sign)
    return {"SignatureDoesNotMatch", "signature does not match"} unless expected == signature
    nil
  end

  def self.aws_encode(text : String, keep_slash : Bool = false) : String
    String.build do |io|
      text.each_byte do |byte|
        char = byte.unsafe_chr
        if char.ascii_alphanumeric? || char.in?('-', '_', '.', '~') || (keep_slash && char == '/')
          io << char
        else
          io << '%' << byte.to_s(16, upcase: true).rjust(2, '0')
        end
      end
    end
  end

  private def error(response : HTTP::Server::Response, status : Int32, code : String, message : String) : Nil
    response.status_code = status
    response.content_type = "application/xml"
    response.print %(<?xml version="1.0"?><Error><Code>#{code}</Code><Message>#{message}</Message></Error>)
  end
end

Spec.before_each { Hotdish::S3::Client.backoff = 1.millisecond }
