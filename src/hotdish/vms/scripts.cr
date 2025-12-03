require "json"
require "./errors"

module Hotdish
  module VMs
    record Script, id : Int64, name : String, body : String, builtin : Bool, created_at : Int64, updated_at : Int64 do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Script
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64) == 1, rs.read(Int64), rs.read(Int64))
      end

      def builtin? : Bool
        @builtin
      end
    end

    module Scripts
      COLUMNS = "id, name, body, builtin, created_at, updated_at"

      ORDER = "builtin DESC, name COLLATE NOCASE, name, id"

      def self.all : Array(Script)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM scripts ORDER BY #{ORDER}") { |rs| Script.from_rs(rs) }
      end

      def self.ordered(ids : Array(Int64)) : Array(Script)
        wanted = ids.uniq
        scripts = all
        wanted.each do |id|
          raise ValidationError.new("that script doesn't exist") unless scripts.any? { |script| script.id == id }
        end
        scripts.select { |script| wanted.includes?(script.id) }
      end

      def self.for_vm(vm_id : Int64) : Array(Script)
        Hotdish.db.reader.query_all(<<-SQL, vm_id) { |rs| Script.from_rs(rs) }
          SELECT s.id, s.name, s.body, s.builtin, s.created_at, s.updated_at
          FROM vm_scripts vs JOIN scripts s ON s.id = vs.script_id
          WHERE vs.vm_id = ?
          ORDER BY vs.position
          SQL
      end

      def self.assign(conn : DB::Connection, vm_id : Int64, scripts : Array(Script)) : Nil
        conn.exec("DELETE FROM vm_scripts WHERE vm_id = ?", vm_id)
        scripts.each_with_index do |script, index|
          conn.exec("INSERT INTO vm_scripts (vm_id, script_id, position) VALUES (?, ?, ?)", vm_id, script.id, index)
        end
      end

      def self.find?(id : Int64) : Script?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM scripts WHERE id = ?", id) { |rs| Script.from_rs(rs) }
      end

      def self.baseline : Script
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM scripts WHERE builtin = 1 ORDER BY id LIMIT 1") { |rs| Script.from_rs(rs) } ||
          raise NotFoundError.new("the Guest baseline script is missing from the database")
      end

      def self.create(name : String, body : String, actor : Audit::Actor) : Script
        name = validate_name(name)
        body = validate_body(body)
        ensure_unique(name, nil)
        id = begin
          Hotdish.db.writer.exec("INSERT INTO scripts (name, body) VALUES (?, ?)", name, body).last_insert_id
        rescue error : SQLite3::Exception
          raise duplicate(error, name, "script.create", actor)
        end
        Audit.record("script.create", actor, name, {"id" => id.to_s})
        find?(id).not_nil!
      end

      def self.update(id : Int64, name : String, body : String, actor : Audit::Actor) : Script
        existing = find?(id) || raise NotFoundError.new("that script no longer exists")
        name = validate_name(name)
        body = validate_body(body)
        ensure_unique(name, id)
        begin
          Hotdish.db.writer.exec("UPDATE scripts SET name = ?, body = ?, updated_at = unixepoch() WHERE id = ?", name, body, id)
        rescue error : SQLite3::Exception
          raise duplicate(error, name, "script.update", actor)
        end
        Audit.record("script.update", actor, name, {"id" => id.to_s, "previous_name" => existing.name})
        find?(id).not_nil!
      end

      def self.delete(id : Int64, actor : Audit::Actor) : Nil
        existing = find?(id) || raise NotFoundError.new("that script no longer exists")
        raise Error.new("#{existing.name} is a built-in script, so it can't be deleted. You can still edit it") if existing.builtin?
        Hotdish.db.writer.exec("DELETE FROM scripts WHERE id = ?", id)
        Audit.record("script.delete", actor, existing.name, {"id" => id.to_s})
      end

      private def self.duplicate(error : SQLite3::Exception, name : String, action : String, actor : Audit::Actor) : Exception
        return error unless VMs.unique_violation?(error)
        Audit.record(action, actor, name, {"error" => "name already taken"}, Audit::Result::Failed)
        ValidationError.new("a script named #{name} already exists")
      end

      private def self.validate_name(name : String) : String
        stripped = name.strip
        raise ValidationError.new("give the script a name") if stripped.empty?
        raise ValidationError.new("script names can be at most 80 characters") if stripped.size > 80
        stripped
      end

      private def self.validate_body(body : String) : String
        normalized = body.gsub("\r\n", "\n")
        raise ValidationError.new("the script has nothing in it") if normalized.strip.empty?
        normalized
      end

      private def self.ensure_unique(name : String, except_id : Int64?) : Nil
        taken = Hotdish.db.reader.query_one?("SELECT id FROM scripts WHERE name = ?", name, as: Int64)
        raise ValidationError.new("a script named #{name} already exists") if taken && taken != except_id
      end
    end
  end
end
