require "json"
require "digest/sha256"

module Hotdish
  module Audit
    Log = ::Log.for("audit")

    GENESIS = "0" * 64

    record Actor, name : String, source_ip : String? = nil, token_name : String? = nil do
      def self.system : Actor
        new("system")
      end
    end

    enum Result
      Ok
      Failed

      def to_s : String
        ok? ? "ok" : "failed"
      end

      def to_s(io : IO) : Nil
        io << to_s
      end
    end

    record Entry, id : Int64, ts : Int64, actor : String, token_name : String?, source_ip : String?, action : String, target : String?, details : String, result : String, prev_hash : String, hash : String

    def self.track(action : String, actor : Actor, target : String, details : Hash(String, String), & : ->) : Nil
      yield
      record(action, actor, target, details)
    rescue error
      record(action, actor, target, details.merge({"error" => error.message.to_s}), Result::Failed)
      raise error
    end

    def self.record(action : String, actor : Actor = Actor.system, target : String? = nil, details = {} of String => String, result : Result = Result::Ok) : Nil
      details_json = details.to_json
      ts = Time.utc.to_unix
      Hotdish.db.transaction do |conn|
        prev = conn.query_one?("SELECT hash FROM audit_log ORDER BY id DESC LIMIT 1", as: String) || GENESIS
        hash = row_hash(prev, ts, actor.name, actor.token_name, actor.source_ip, action, target, details_json, result.to_s)
        conn.exec(<<-SQL, ts, actor.name, actor.token_name, actor.source_ip, action, target, details_json, result.to_s, prev, hash)
          INSERT INTO audit_log (ts, actor, token_name, source_ip, action, target, details, result, prev_hash, hash)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
      end
      Log.info &.emit(action, actor: actor.name, target: target.to_s, result: result.to_s, details: details_json)
    end

    def self.row_hash(prev : String, ts : Int64, actor : String, token_name : String?, source_ip : String?, action : String, target : String?, details : String, result : String) : String
      row = [ts.to_s, actor, token_name || "", source_ip || "", action, target || "", details, result].to_json
      Digest::SHA256.hexdigest(prev + row)
    end

    def self.verify : Int64?
      prev : String? = nil
      broken = nil
      Hotdish.db.reader.query_each("SELECT id, ts, actor, token_name, source_ip, action, target, details, result, prev_hash, hash FROM audit_log ORDER BY id") do |rs|
        next if broken
        id = rs.read(Int64)
        ts = rs.read(Int64)
        actor = rs.read(String)
        token_name = rs.read(String?)
        source_ip = rs.read(String?)
        action = rs.read(String)
        target = rs.read(String?)
        details = rs.read(String)
        result = rs.read(String)
        prev_hash = rs.read(String)
        hash = rs.read(String)
        if prev && prev_hash != prev
          broken = id
          next
        end
        broken = id unless row_hash(prev_hash, ts, actor, token_name, source_ip, action, target, details, result) == hash
        prev = hash
      end
      broken
    end
  end
end
