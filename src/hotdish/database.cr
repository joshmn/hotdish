require "./sqlite_support"
require "db"
require "sqlite3"

module Hotdish
  record Migration, version : Int32, name : String, sql : String

  CONTROLLER_MIGRATIONS = {% begin %}
    [
      {% for name in `ls #{__DIR__}/../../db/migrations`.lines.sort %}
        Migration.new({{ name.split("_")[0].to_i }}, {{ name }}, {{ read_file("#{__DIR__}/../../db/migrations/#{name.id}") }}),
      {% end %}
    ] of Migration
  {% end %}

  AGENT_MIGRATIONS = {% begin %}
    [
      {% for name in `ls #{__DIR__}/../../db/agent_migrations`.lines.sort %}
        Migration.new({{ name.split("_")[0].to_i }}, {{ name }}, {{ read_file("#{__DIR__}/../../db/agent_migrations/#{name.id}") }}),
      {% end %}
    ] of Migration
  {% end %}

  class Database
    Log = ::Log.for("db")

    getter path : String
    getter writer : DB::Database
    getter reader : DB::Database

    def initialize(@path : String)
      params = "journal_mode=wal&busy_timeout=5000&foreign_keys=true&synchronous=normal"
      @writer = DB.open("sqlite3://#{path}?#{params}&max_pool_size=1&initial_pool_size=1")
      @reader = DB.open("sqlite3://#{path}?#{params}&max_pool_size=8&initial_pool_size=1")
      configure_pool(@writer)
      configure_pool(@reader)
    end

    private def configure_pool(pool : DB::Database) : Nil
      pool.setup_connection do |connection|
        connection.exec "PRAGMA journal_mode=wal"
        connection.exec "PRAGMA busy_timeout=5000"
        connection.exec "PRAGMA foreign_keys=ON"
        connection.exec "PRAGMA synchronous=NORMAL"
      end
    end

    def migrate!(migrations : Array(Migration)) : Nil
      writer.exec "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_at INTEGER NOT NULL DEFAULT (unixepoch()))"
      applied = writer.query_all("SELECT version FROM schema_migrations", as: Int32).to_set
      writer.exec "PRAGMA legacy_alter_table=OFF"
      migrations.sort_by(&.version).each do |migration|
        next if applied.includes?(migration.version)
        writer.transaction do |tx|
          conn = tx.connection
          Database.statements(migration.sql).each { |sql| conn.exec(sql) }
          conn.exec "INSERT INTO schema_migrations (version) VALUES (?)", migration.version
        end
        Log.info { "applied migration #{migration.name}" }
      end
    end

    def self.statements(sql : String) : Array(String)
      statements = [] of String
      current = String::Builder.new
      in_trigger = false
      sql.each_line do |line|
        stripped = line.strip
        next if stripped.empty? && current.empty?
        current << line << '\n'
        in_trigger = true if stripped.matches?(/^CREATE\s+TRIGGER/i)
        finished = in_trigger ? stripped.matches?(/^END;$/i) : stripped.ends_with?(";")
        next unless finished
        statements << current.to_s.strip.rchop(";")
        current = String::Builder.new
        in_trigger = false
      end
      rest = current.to_s.strip
      statements << rest.rchop(";") unless rest.empty?
      statements
    end

    def transaction(& : DB::Connection -> T) : T forall T
      result = nil
      writer.transaction do |tx|
        result = yield tx.connection
      end
      result.as(T)
    end

    def vacuum_into(destination : String) : Nil
      writer.exec "VACUUM INTO ?", destination
    end

    def close : Nil
      writer.close
      reader.close
    end
  end

  class_property! db : Database
  class_property! agent_db : Database
end
