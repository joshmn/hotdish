require "json"

module Hotdish
  module SSHKeys
    class Error < Exception
    end

    class InvalidKey < Error
    end

    class DuplicateKey < Error
    end

    class NotFound < Error
    end

    KEY_PATTERN = /\A(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+\/]+={0,3}(?: [^\r\n]*)?\z/

    record Key, id : Int64, name : String, public_key : String, fingerprint : String, created_at : Int64 do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Key
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64))
      end

      def key_type : String
        public_key.split(' ').first
      end

      def comment : String
        public_key.split(' ', 3)[2]? || ""
      end
    end

    COLUMNS = "id, name, public_key, fingerprint, created_at"

    def self.all : Array(Key)
      Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM ssh_keys ORDER BY name, id") { |rs| Key.from_rs(rs) }
    end

    def self.record_for_vm(conn : DB::Connection, vm_id : Int64, keys : Array(Key)) : Nil
      keys.each do |key|
        conn.exec("INSERT OR IGNORE INTO vm_ssh_keys (vm_id, name, fingerprint) VALUES (?, ?, ?)", vm_id, key.name, key.fingerprint)
      end
    end

    def self.names_for_vm(vm_id : Int64) : Array(String)
      Hotdish.db.reader.query_all("SELECT name FROM vm_ssh_keys WHERE vm_id = ? ORDER BY name", vm_id, as: String)
    end

    def self.find?(id : Int64) : Key?
      Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM ssh_keys WHERE id = ?", id) { |rs| Key.from_rs(rs) }
    end

    def self.add(name : String, public_key : String, actor : Audit::Actor) : Key
      label = name.strip
      raise InvalidKey.new("give the key a name") if label.empty?
      raise InvalidKey.new("key names can't be longer than 80 characters") if label.size > 80
      text = public_key.strip
      raise InvalidKey.new("paste a public key, not a private one") if text.includes?("PRIVATE KEY")
      raise InvalidKey.new("paste one public key at a time, on a single line") if text.includes?('\n')
      raise InvalidKey.new("that doesn't look like an SSH public key") unless text.matches?(KEY_PATTERN)

      result = Shell.run("ssh-keygen", ["-lf", "-"], input: text + "\n")
      unless result.success?
        detail = result.stderr.strip.presence || result.stdout.strip.presence || "ssh-keygen rejected it"
        raise InvalidKey.new("that isn't a valid SSH public key: #{detail}")
      end
      fingerprint = result.stdout.split.find(&.starts_with?("SHA256:")) ||
                    result.stdout.split[1]? ||
                    raise InvalidKey.new("couldn't read a fingerprint for that key")

      existing = Hotdish.db.reader.query_one?("SELECT name FROM ssh_keys WHERE fingerprint = ?", fingerprint, as: String)
      raise DuplicateKey.new("that key is already added as #{existing}") if existing

      id = begin
        Hotdish.db.writer.exec("INSERT INTO ssh_keys (name, public_key, fingerprint) VALUES (?, ?, ?)", label, text, fingerprint).last_insert_id
      rescue error : SQLite3::Exception
        raise error unless error.message.to_s.includes?("UNIQUE constraint failed")
        Audit.record("ssh_key.add", actor, label, {"error" => "duplicate key", "fingerprint" => fingerprint}, Audit::Result::Failed)
        raise DuplicateKey.new("that key is already added")
      end
      Audit.record("ssh_key.add", actor, label, {"fingerprint" => fingerprint})
      find?(id).not_nil!
    end

    def self.remove(id : Int64, actor : Audit::Actor) : Nil
      key = find?(id) || raise NotFound.new("that key no longer exists")
      Hotdish.db.writer.exec("DELETE FROM ssh_keys WHERE id = ?", id)
      Audit.record("ssh_key.remove", actor, key.name, {"fingerprint" => key.fingerprint})
    end
  end
end
