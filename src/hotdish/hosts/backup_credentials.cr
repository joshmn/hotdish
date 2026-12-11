require "../remote/controller"

module Hotdish
  module Hosts
    module BackupCredentials
      enum Change
        Cleared
        Prefix
        Keys
      end

      class Invalid < Exception
      end

      def self.save(host_id : Int64, access : String, secret : String, prefix : String, clear : Bool, actor : Audit::Actor) : Change
        name, kind, custom = Hotdish.db.reader.query_one("SELECT name, kind, (s3_access_key IS NOT NULL AND s3_secret_key IS NOT NULL) FROM hosts WHERE id = ?", host_id, as: {String, String, Int64})
        raise Invalid.new("The local host uses the panel's S3 settings, so there's nothing to set here.") if kind == "local"

        access = access.strip
        secret = secret.strip
        prefix = prefix.strip.strip('/').presence
        change = if clear
                   Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = NULL, s3_secret_key = NULL, s3_prefix = NULL WHERE id = ?", host_id)
                   Change::Cleared
                 elsif access.empty? && secret.empty? && custom != 0
                   Hotdish.db.writer.exec("UPDATE hosts SET s3_prefix = ? WHERE id = ?", prefix, host_id)
                   Change::Prefix
                 else
                   raise Invalid.new("Enter both the access key and the secret key.") if access.empty? || secret.empty?
                   box = Hotdish.secret_box
                   Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix, host_id)
                   Change::Keys
                 end
        Audit.record(change.cleared? ? "host.s3_cleared" : "host.s3_set", actor, target: "host:#{name}")
        Remote::Controller.push_config(host_id)
        change
      end
    end
  end
end
