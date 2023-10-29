require "../files"
require "file_utils"
require "json"
require "../paths"
require "../shell"
require "../kit"
require "./errors"
require "./prompt"

module Hotdish
  module CLI
    module Importer
      def self.from_export(path : String, passphrase : String) : Nil
        staging = File.join(Dir.tempdir, "hotdish-import-#{Random::Secure.hex(6)}")
        begin
          Remote::Export.import(path, passphrase, staging)
          place(staging)
        rescue error : Remote::Export::Error | Kit::Error
          raise Failure.new(error.message || "couldn't open the export")
        ensure
          FileUtils.rm_rf(staging)
        end
      end

      def self.place(staging : String) : Nil
        database = File.join(staging, "controller", "hotdish.db")
        raise Failure.new("there's no database in that export") unless File.file?(database)
        Dir.mkdir_p(Paths.etc)
        Remote::Export.copy(File.join(staging, "etc", "secret.key"), Paths.secret_key)
        File.chmod(Paths.secret_key, 0o600) if File.exists?(Paths.secret_key)
        Hotdish.delete_file?(Paths.database)
        Hotdish.delete_file?("#{Paths.database}-wal")
        Hotdish.delete_file?("#{Paths.database}-shm")
        Remote::Export.copy(database, Paths.database)
        File.chmod(Paths.database, 0o600)
        Remote::Export.copy_tree(File.join(staging, "controller", "keys"), Paths.keys)
        Remote::Export.copy_tree(File.join(staging, "controller", "recordings"), Paths.recordings)
        Dir.glob(File.join(Paths.keys, "*")).each { |file| File.chmod(file, 0o600) if File.file?(file) }
        File.chmod(Paths.keys, 0o700)
      end

      def self.from_s3(kit_path : String, passphrase : String) : Nil
        kit = begin
          JSON.parse(String.new(Kit.open(File.open(kit_path, "rb", &.getb_to_end), passphrase)))
        rescue error : Kit::Error
          raise Failure.new(error.message || "couldn't open the recovery kit")
        end
        Dir.mkdir_p(Paths.etc)
        Dir.mkdir_p(Paths.keys, 0o700)
        write_secret(Paths.secret_key, kit["secret_key"].as_s + "\n")
        write_secret(Keys.age_identity_path, kit["age_identity"].as_s)
        write_secret(Keys.ssh_private_key_path, kit["ssh_private_key"].as_s)
        write_secret(Keys.ssh_public_key_path, kit["ssh_public_key"].as_s + "\n")
        target = s3_target
        client = S3::Client.new(target)
        keys = client.list(Backups::Naming.db_prefix(target.prefix)).select(&.ends_with?(".db.zst.age"))
        keys.sort!
        raise Failure.new("found no database backups under #{target.prefix} in bucket #{target.bucket}") if keys.empty?
        latest = keys.last
        puts "pulling #{latest}"
        work = File.join(Dir.tempdir, "hotdish-import-#{Random::Secure.hex(6)}")
        Dir.mkdir_p(work, 0o700)
        begin
          encrypted = File.join(work, "db.zst.age")
          compressed = File.join(work, "db.zst")
          File.open(encrypted, "w", perm: 0o600) { |file| client.download_stream(latest, file) { |_done, _total| } }
          Shell.run!("age", ["-d", "-i", Keys.age_identity_path, "-o", compressed, encrypted])
          Hotdish.delete_file?(Paths.database)
          Shell.run!("zstd", ["-d", "-q", "-f", compressed, "-o", Paths.database])
          File.chmod(Paths.database, 0o600)
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.s3_target : HostTypes::S3Target
        ask = ->(env : String, label : String, secret : Bool) do
          ENV[env]? || (secret ? Prompt.secret("#{label}: ") : Prompt.line("#{label}: "))
        end
        HostTypes::S3Target.new(
          endpoint: ask.call("HOTDISH_S3_ENDPOINT", "s3 endpoint (blank for aws)", false),
          region: ask.call("HOTDISH_S3_REGION", "s3 region", false),
          bucket: ask.call("HOTDISH_S3_BUCKET", "bucket", false),
          prefix: ask.call("HOTDISH_S3_PREFIX", "prefix (blank for none)", false),
          access_key: ask.call("HOTDISH_S3_ACCESS_KEY", "access key", false),
          secret_key: ask.call("HOTDISH_S3_SECRET_KEY", "secret key", true),
          path_style: (ENV["HOTDISH_S3_PATH_STYLE"]? || "false") == "true"
        )
      end

      private def self.write_secret(path : String, content : String) : Nil
        File.open(path, "w", perm: 0o600, &.print(content))
        File.chmod(path, 0o600)
      end
    end
  end
end
