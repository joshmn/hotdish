require "../../secret_box"
require "./request"

module Hotdish
  module Remote
    class Installer
      module Pending
        record Install,
          id : Int64,
          address : String,
          port : Int32,
          username : String,
          name : String?,
          status : String,
          error : String?,
          job_id : Int64?,
          updated_at : Int64 do
          def label : String
            name || address
          end

          def failed? : Bool
            status == "failed"
          end
        end

        COLUMNS = "id, address, port, username, name, status, error, job_id, updated_at"

        def self.all : Array(Install)
          Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM host_installs ORDER BY created_at", as: {Int64, String, Int32, String, String?, String, String?, Int64?, Int64}).map { |row| Install.new(*row) }
        end

        def self.find(id : Int64) : Install?
          Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM host_installs WHERE id = ?", id, as: {Int64, String, Int32, String, String?, String, String?, Int64?, Int64}).try { |row| Install.new(*row) }
        end

        def self.save(request : Request) : Int64
          auth = request.password ? "password" : "key"
          secret = Hotdish.secret_box.encrypt(request.password || request.private_key || "")
          Hotdish.db.writer.exec(<<-SQL, request.address, request.port, request.username, request.name, request.bridge, request.create_bridge ? 1 : 0, auth, secret, request.tailscale ? 1 : 0)
            INSERT INTO host_installs (address, port, username, name, bridge, create_bridge, auth, secret, tailscale, status, error, job_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'installing', NULL, NULL)
            ON CONFLICT (address, port) DO UPDATE SET username = excluded.username, name = excluded.name, bridge = excluded.bridge,
              create_bridge = excluded.create_bridge, auth = excluded.auth, secret = excluded.secret, tailscale = excluded.tailscale, status = 'installing', error = NULL,
              job_id = NULL, updated_at = unixepoch()
            SQL
          Hotdish.db.reader.query_one("SELECT id FROM host_installs WHERE address = ? AND port = ?", request.address, request.port, as: Int64)
        end

        def self.request_for(id : Int64) : Request?
          row = Hotdish.db.reader.query_one?("SELECT address, port, username, name, bridge, create_bridge, auth, secret, tailscale FROM host_installs WHERE id = ?", id, as: {String, Int32, String, String?, String?, Int64, String, String, Int64})
          return nil unless row
          address, port, username, name, bridge, create_bridge, auth, secret, tailscale = row
          plain = Hotdish.secret_box.decrypt(secret)
          password = auth == "password" ? plain : nil
          key = auth == "key" ? plain : nil
          Request.new(address, port, username, password, key, name, bridge, create_bridge == 1, tailscale == 1)
        end

        def self.started(id : Int64, job_id : Int64) : Nil
          Hotdish.db.writer.exec("UPDATE host_installs SET status = 'installing', error = NULL, job_id = ?, updated_at = unixepoch() WHERE id = ?", job_id, id)
        end

        def self.failed(id : Int64, error : String) : Nil
          Hotdish.db.writer.exec("UPDATE host_installs SET status = 'failed', error = ?, updated_at = unixepoch() WHERE id = ?", error[0, 1000], id)
        end

        def self.delete(id : Int64) : Nil
          Hotdish.db.writer.exec("DELETE FROM host_installs WHERE id = ?", id)
        end
      end
    end
  end
end
