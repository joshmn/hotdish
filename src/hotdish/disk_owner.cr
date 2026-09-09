require "./paths"
require "./shell"

module Hotdish
  module DiskOwner
    FILE_NAME = /\A[a-z][a-z0-9-]{0,62}\.qcow2(\.hd-\d{8}T\d{6}Z)?\z/
    TIMEOUT   = 60.seconds

    class Error < Exception
    end

    class_property uid : String = LibC.getuid.to_s

    def self.files(vm : String) : Array(String)
      base = File.basename(Paths.disk(vm))
      return [] of String unless Dir.exists?(Paths.disks)
      Dir.children(Paths.disks)
        .select { |entry| (entry == base || entry.starts_with?("#{base}.")) && FILE_NAME.matches?(entry) }
        .sort
        .map { |entry| File.join(Paths.disks, entry) }
    end

    def self.reclaim(vm : String) : Nil
      files(vm).each { |path| reclaim_file(path) }
    end

    def self.reclaim_file(path : String) : Nil
      info = File.info?(path, follow_symlinks: false) || return
      return if info.owner_id == uid
      result = Shell.run("sudo", ["-n", Paths.helper, "own-vm-disk", path], timeout: TIMEOUT)
      return if result.success?
      detail = result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")) || "exit #{result.exit_code}"
      raise Error.new("libvirt left #{File.basename(path)} owned by another user, and the root helper couldn't hand it back to hotdish: #{detail}")
    end
  end
end
