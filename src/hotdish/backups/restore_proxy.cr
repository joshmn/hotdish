module Hotdish
  module Backups
    module RestoreProxy
      record Grant, host_id : Int64, destination_id : Int64, key : String, expires : Int64 do
        include JSON::Serializable
      end

      def self.url(host_id : Int64, destination_id : Int64, key : String, expires : Int64) : String
        grant = Grant.new(host_id, destination_id, key, expires)
        token = Base64.urlsafe_encode(Hotdish.secret_box.encrypt("restore:" + grant.to_json), padding: false)
        "hotdish://panel/agent/backup/#{token}"
      end

      def self.open(token : String, host_id : Int64) : Grant?
        raw = Hotdish.secret_box.decrypt(Base64.decode_string(token))
        return unless raw.starts_with?("restore:")
        grant = Grant.from_json(raw.lchop("restore:"))
        grant if grant.host_id == host_id && grant.expires > Time.utc.to_unix
      rescue
        nil
      end

      def self.serve(io : IO, token : String, host_id : Int64, range : String?) : Nil
        grant = open(token, host_id) || return Remote::Listener.respond(io, 403, "expired")
        target = Destinations.resolve(grant.destination_id)
        client = SftpClient.new(target.ssh, target.transfer)
        key = target.key(grant.key)
        size = client.head(key) || return Remote::Listener.respond(io, 404, "no such file")
        first = 0_i64
        last = size - 1
        if range
          match = range.match(/\Abytes=(\d+)-(\d*)\z/) || return Remote::Listener.respond(io, 416, "invalid range")
          first = match[1].to_i64? || size
          last = {match[2].to_i64? || last, last}.min
          return Remote::Listener.respond(io, 416, "invalid range") if first > last
          io << "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes #{first}-#{last}/#{size}\r\n"
        else
          io << "HTTP/1.1 200 OK\r\n"
        end
        count = last - first + 1
        io << "Content-Length: #{count}\r\nContent-Type: application/octet-stream\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        client.download_stream(key, io, offset: first, count: count) { } if count > 0
        io.flush
      end
    end
  end
end
