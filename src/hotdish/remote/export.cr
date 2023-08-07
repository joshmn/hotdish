require "file_utils"
require "../kit"
require "./remote"

module Hotdish
  module Remote
    module Export
      class Error < Exception
      end

      record Manifest, version : String, created_at : Int64, files : Array(String) do
        include JSON::Serializable
      end

      def self.stage(into : String) : Array(String)
        controller = File.join(into, "controller")
        etc = File.join(into, "etc")
        Dir.mkdir_p(File.join(controller, "keys"))
        Dir.mkdir_p(File.join(controller, "recordings"))
        Dir.mkdir_p(etc)
        Hotdish.db.vacuum_into(File.join(controller, "hotdish.db"))
        copy(Paths.secret_key, File.join(etc, "secret.key"))
        copy(Paths.config_file, File.join(etc, "config.yml"))
        copy_tree(Paths.keys, File.join(controller, "keys"))
        copy_tree(Paths.recordings, File.join(controller, "recordings"))
        Dir.glob(File.join(into, "**", "*"), match_hidden: true).select { |path| File.file?(path) }.map { |path| path.lchop(into).lchop('/') }.sort
      end

      def self.copy(source : String, destination : String) : Nil
        return unless File.file?(source)
        FileUtils.cp(source, destination)
        File.chmod(destination, File.info(source).permissions.value)
      end

      def self.copy_tree(source : String, destination : String) : Nil
        return unless Dir.exists?(source)
        Dir.each_child(source) do |child|
          from = File.join(source, child)
          to = File.join(destination, child)
          if File.directory?(from)
            Dir.mkdir_p(to)
            copy_tree(from, to)
          else
            copy(from, to)
          end
        end
      end

      def self.write(path : String, passphrase : String) : Manifest
        raise Error.new("an export needs a passphrase") if passphrase.empty?
        work = File.join(Dir.tempdir, "hotdish-export-#{Random::Secure.hex(6)}")
        stage = File.join(work, "stage")
        Dir.mkdir_p(stage)
        File.chmod(work, 0o700)
        begin
          files = stage(stage)
          manifest = Manifest.new(Hotdish::VERSION, Remote.now, files)
          File.write(File.join(stage, "manifest.json"), manifest.to_json)
          tarball = File.join(work, "bundle.tar")
          Shell.run!("tar", ["-cf", tarball, "-C", stage, "."])
          sealed = Kit.seal(File.read(tarball).to_slice, passphrase)
          File.write(path, sealed, perm: 0o600)
          manifest
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.import(path : String, passphrase : String, destination_root : String) : Manifest
        sealed = File.open(path, "rb", &.getb_to_end)
        plain = begin
          Kit.open(sealed, passphrase)
        rescue error : Kit::Error
          raise Error.new(error.message || "couldn't open the export")
        end
        work = File.join(Dir.tempdir, "hotdish-import-#{Random::Secure.hex(6)}")
        unpacked = File.join(work, "unpacked")
        Dir.mkdir_p(unpacked)
        File.chmod(work, 0o700)
        begin
          tarball = File.join(work, "bundle.tar")
          File.write(tarball, plain, perm: 0o600)
          Shell.run!("tar", ["-xf", tarball, "-C", unpacked])
          check_tree(unpacked)
          manifest = Manifest.from_json(File.read(File.join(unpacked, "manifest.json")))
          Dir.mkdir_p(destination_root)
          Shell.run!("cp", ["-Rp", "#{unpacked}/.", destination_root])
          manifest
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.check_tree(root : String) : Nil
        Dir.glob(File.join(root, "**", "*"), match_hidden: true).each do |entry|
          info = File.info(entry, follow_symlinks: false)
          raise Error.new("the export holds a link or special file, so it wasn't unpacked") unless info.file? || info.directory?
        end
        raise Error.new("that isn't a Hot Dish export") unless File.exists?(File.join(root, "manifest.json"))
      end
    end
  end
end
