require "../files"
require "file_utils"
require "../kit"
require "./remote"
require "./pki"

module Hotdish
  module Remote
    module Export
      MAX_BYTES = 2_i64 * 1024 * 1024 * 1024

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
          size = File.size(tarball)
          raise Error.new("this panel's data is #{size // (1024 * 1024)} MiB, more than the #{MAX_BYTES // (1024 * 1024 * 1024)} GiB an export can hold. trim the recordings and try again") if size > MAX_BYTES
          sealed = Kit.seal(File.read(tarball).to_slice, passphrase)
          File.write(path, sealed, perm: 0o600)
          manifest
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.import(path : String, passphrase : String, destination_root : String) : Manifest
        raise Error.new("that file is too big to be an export") if File.size(path) > MAX_BYTES + 1024 * 1024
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
          Shell.run!("tar", ["--no-same-owner", "--no-same-permissions", "-xf", tarball, "-C", unpacked])
          check_tree(unpacked)
          manifest = Manifest.from_json(File.read(File.join(unpacked, "manifest.json")))
          verify_manifest(unpacked, manifest)
          Dir.mkdir_p(destination_root)
          Shell.run!("cp", ["-Rp", "#{unpacked}/.", destination_root])
          rotate_server(destination_root)
          manifest
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.rotate_server(destination_root : String) : Nil
        keys = File.join(destination_root, "controller", "keys")
        Hotdish.delete_file?(File.join(keys, File.basename(PKI.server_cert_path)))
        Hotdish.delete_file?(File.join(keys, File.basename(PKI.server_key_path)))
      end

      def self.verify_manifest(root : String, manifest : Manifest) : Nil
        listed = manifest.files.to_set
        found = Dir.glob(File.join(root, "**", "*"), match_hidden: true).select { |path| File.file?(path) }.map { |path| path.lchop(root).lchop('/') }.reject { |path| path == "manifest.json" }.to_set
        missing = listed - found
        extra = found - listed
        raise Error.new("the manifest lists #{missing.first}, but it isn't in the export") unless missing.empty?
        raise Error.new("the export holds #{extra.first}, which its manifest doesn't list") unless extra.empty?
        manifest.files.each do |entry|
          raise Error.new("the manifest names #{entry}, which points outside the export") if entry.starts_with?('/') || entry.split('/').includes?("..")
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
