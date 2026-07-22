require "digest/sha256"
require "random/secure"
require "./errors"

module Hotdish
  module Auth
    module APITokens
      PREFIX         = "hd_"
      SCOPES         = ["read", "full"]
      TOUCH_INTERVAL = 60
      COLUMNS        = "id, name, scope, last_used_at, revoked_at, created_at, last_used_ip"

      record Token, id : Int64, name : String, scope : String, last_used_at : Int64?, revoked_at : Int64?, created_at : Int64, last_used_ip : String? = nil do
        def revoked? : Bool
          !revoked_at.nil?
        end

        def read_only? : Bool
          scope == "read"
        end
      end

      def self.hash_token(raw : String) : String
        Digest::SHA256.hexdigest(raw)
      end

      def self.generate : String
        PREFIX + Random::Secure.urlsafe_base64(32, padding: false)
      end

      def self.create(name : String, scope : String, actor : Audit::Actor = Audit::Actor.system) : {String, Token}
        clean = name.strip
        raise ValidationError.new("give the token a name") if clean.empty?
        raise ValidationError.new("token names are limited to 60 characters") if clean.size > 60
        raise ValidationError.new("scope must be read or full") unless SCOPES.includes?(scope)
        taken = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM api_tokens WHERE lower(name) = lower(?) AND revoked_at IS NULL", clean, as: Int64)
        raise ValidationError.new("a token with that name already exists") if taken > 0
        raw = generate
        id = Hotdish.db.writer.exec("INSERT INTO api_tokens (name, token_hash, scope) VALUES (?, ?, ?)", clean, hash_token(raw), scope).last_insert_id
        Audit.record("token.create", actor, target: clean, details: {scope: scope, token_id: id})
        {raw, find(id).as(Token)}
      end

      def self.find(id : Int64) : Token?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM api_tokens WHERE id = ?", id) { |row| read(row) }
      end

      def self.all : Array(Token)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM api_tokens ORDER BY id DESC") { |row| read(row) }
      end

      def self.authenticate(raw : String, now : Time = Time.utc, ip : String? = nil) : Token?
        return unless raw.starts_with?(PREFIX) && raw.size <= 128
        token = Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM api_tokens WHERE token_hash = ? AND revoked_at IS NULL", hash_token(raw)) { |row| read(row) }
        return unless token
        stamp = now.to_unix
        if token.last_used_at.nil? || stamp - token.last_used_at.as(Int64) >= TOUCH_INTERVAL || (ip && ip != token.last_used_ip)
          Hotdish.db.writer.exec("UPDATE api_tokens SET last_used_at = ?, last_used_ip = COALESCE(?, last_used_ip) WHERE id = ?", stamp, ip, token.id)
        end
        token
      end

      def self.revoke(id : Int64, actor : Audit::Actor = Audit::Actor.system) : Bool
        token = find(id)
        return false unless token
        return false if token.revoked?
        Hotdish.db.writer.exec("UPDATE api_tokens SET revoked_at = unixepoch() WHERE id = ? AND revoked_at IS NULL", id)
        Audit.record("token.revoke", actor, target: token.name, details: {token_id: id})
        true
      end

      private def self.read(rs : DB::ResultSet) : Token
        Token.new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64?), rs.read(Int64?), rs.read(Int64), rs.read(String?))
      end
    end
  end
end
