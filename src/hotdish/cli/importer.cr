require "file_utils"
require "json"
require "../paths"
require "../config"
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
          if Remote::Export.panel_identity?(staging)
            puts "kept the panel's certificate, so your hosts reconnect on their own once they can reach this panel"
          else
            puts "this export has no panel certificate, so your hosts have to be added again"
          end
          config_notes(File.join(staging, "etc", "config.yml")).each { |line| puts line }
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
        remove_database
        Remote::Export.copy(database, Paths.database)
        File.chmod(Paths.database, 0o600)
        Remote::Export.copy_tree(File.join(staging, "controller", "keys"), Paths.keys)
        Remote::Export.copy_tree(File.join(staging, "controller", "recordings"), Paths.recordings)
        Dir.glob(File.join(Paths.keys, "*")).each { |file| File.chmod(file, 0o600) if File.file?(file) }
        File.chmod(Paths.keys, 0o700)
      end

      def self.config_notes(exported : String, current_path : String = Paths.config_file) : Array(String)
        return [] of String unless File.file?(exported)
        old = begin
          Config.load(exported)
        rescue YAML::Error
          return ["couldn't read the export's config.yml, so it was left out"]
        end
        unless File.exists?(current_path)
          begin
            File.write(current_path, File.read(exported), perm: 0o640)
            return ["no config.yml here yet, so the export's was copied in"]
          rescue File::Error
          end
        end
        current = File.exists?(current_path) ? Config.load(current_path) : Config.new
        differences = [] of String
        differences << "listen was #{old.listen}, now #{current.listen}" if old.listen != current.listen
        differences << "port was #{old.port}, now #{current.port}" if old.port != current.port
        differences << "role was #{old.role.to_s.downcase}, now #{current.role.to_s.downcase}" if old.role != current.role
        differences << "host_driver was #{old.host_driver}, now #{current.host_driver}" if old.host_driver != current.host_driver
        return [] of String if differences.empty?
        notes = ["config.yml here differs from the old panel's: #{differences.join(", ")}"]
        notes << "the old panel ran vms too, and this one won't until role is all" if old.role.all? && !current.role.all?
        notes << "to go back to the old settings, edit #{current_path} as root and restart hotdish"
        notes
      rescue error : YAML::Error
        ["couldn't compare config.yml with the old panel's: #{error.message}"]
      end

      def self.from_database(kit_path : String, passphrase : String, file : String? = nil) : Nil
        kit = begin
          JSON.parse(String.new(Kit.open(File.open(kit_path, "rb", &.getb_to_end), passphrase)))
        rescue error : Kit::Error
          raise Failure.new(error.message || "couldn't open the recovery kit")
        end
        work = File.join(Paths.controller, "hotdish-import-#{Random::Secure.hex(6)}")
        Dir.mkdir(work, 0o700)
        begin
          identity = File.join(work, "identity")
          write_secret(identity, kit["age_identity"].as_s)
          encrypted = file.try { |path| File.expand_path(path) } || download_database(work)
          compressed = File.join(work, "db.zst")
          database = File.join(work, "hotdish.db")
          Shell.run!("age", ["-d", "-i", identity, "-o", compressed, encrypted])
          Shell.run!("zstd", ["-d", "-q", compressed, "-o", database])
          unless File.open(database) { |input| input.gets(16) } == "SQLite format 3\0"
            raise Failure.new("the backup doesn't contain a SQLite database")
          end
          File.chmod(database, 0o600)
          install_keys(kit)
          remove_database
          File.rename(database, Paths.database)
        ensure
          FileUtils.rm_rf(work)
        end
      end

      private def self.download_database(work : String) : String
        target = s3_target
        client = S3::Client.new(target)
        keys = client.list(Backups::Naming.db_prefix(target.prefix)).select(&.ends_with?(".db.zst.age"))
        keys.sort!
        raise Failure.new("found no database backups under #{target.prefix} in bucket #{target.bucket}") if keys.empty?
        latest = keys.last
        puts "pulling #{latest}"
        encrypted = File.join(work, "db.zst.age")
        File.open(encrypted, "w", perm: 0o600) { |file| client.download_stream(latest, file) { |_done, _total| } }
        encrypted
      end

      private def self.install_keys(kit : JSON::Any) : Nil
        Dir.mkdir_p(Paths.etc)
        Dir.mkdir_p(Paths.keys, 0o700)
        write_secret(Paths.secret_key, kit["secret_key"].as_s + "\n")
        write_secret(Keys.age_identity_path, kit["age_identity"].as_s)
        write_secret(Keys.ssh_private_key_path, kit["ssh_private_key"].as_s)
        write_secret(Keys.ssh_public_key_path, kit["ssh_public_key"].as_s + "\n")
        if Keys::PANEL_IDENTITY.keys.all? { |field| kit[field]?.try(&.as_s?) }
          Keys::PANEL_IDENTITY.each { |field, name| write_secret(File.join(Paths.keys, name), kit[field].as_s) }
          puts "kept the panel's certificate, so your hosts reconnect on their own once they can reach this panel"
        else
          puts "this recovery kit has no panel certificate, so your hosts have to be added again. if the old panel still runs, download a new recovery kit from it and import with that instead"
        end
      end

      def self.s3_target : HostTypes::S3Target
        ask = ->(env : String, label : String, secret : Bool) do
          ENV[env]? || (secret ? Prompt.secret("#{label}: ") : Prompt.line("#{label}: "))
        end
        HostTypes::S3Target.new(
          endpoint: ask.call("HOTDISH_S3_ENDPOINT", "s3 endpoint (blank for aws)", false),
          region: ask.call("HOTDISH_S3_REGION", "s3 region (blank for #{S3::DEFAULT_REGION})", false).strip.presence || S3::DEFAULT_REGION,
          bucket: ask.call("HOTDISH_S3_BUCKET", "bucket", false),
          prefix: ask.call("HOTDISH_S3_PREFIX", "prefix (blank for none)", false),
          access_key: ask.call("HOTDISH_S3_ACCESS_KEY", "access key", false),
          secret_key: ask.call("HOTDISH_S3_SECRET_KEY", "secret key", true),
          path_style: (ENV["HOTDISH_S3_PATH_STYLE"]? || "false") == "true"
        )
      end

      def self.remove_database : Nil
        ["", "-wal", "-shm"].each { |suffix| File.delete?(Paths.database + suffix) }
      end

      private def self.write_secret(path : String, content : String) : Nil
        File.open(path, "w", perm: 0o600, &.print(content))
        File.chmod(path, 0o600)
      end
    end
  end
end
