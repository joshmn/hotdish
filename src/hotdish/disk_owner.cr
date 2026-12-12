require "./paths"
require "./disk_places"
require "./shell"

module Hotdish
  module DiskOwner
    FILE_NAME = /\A([a-z][a-z0-9-]{0,62})(?:_[a-z][a-z0-9]{0,11})?\.qcow2(?:\.hd-\d{8}T\d{6}Z)?\z/
    TIMEOUT   = 60.seconds

    class Error < Exception
    end

    class_property uid : String = LibC.getuid.to_s

    def self.files(vm : String) : Array(String)
      return [] of String unless Dir.exists?(Paths.disks)
      Dir.children(Paths.disks)
        .select { |entry| FILE_NAME.match(entry).try(&.[1]) == vm }
        .sort
        .map { |entry| File.join(Paths.disks, entry) }
    end

    def self.reclaim(vm : String) : Nil
      files(vm).each { |path| reclaim_file(path) }
      DiskPlaces.for(vm).each { |place| reclaim_outside(vm, place.source) }
    end

    def self.delete_outside(vm : String, path : String) : Nil
      outside("delete", vm, path, "the root helper couldn't delete #{path}")
    end

    private def self.reclaim_outside(vm : String, path : String) : Nil
      info = File.info?(path, follow_symlinks: false) || return
      return if info.owner_id == uid
      outside("own", vm, path, "the root helper couldn't hand #{path} to hotdish")
    end

    private def self.outside(action : String, vm : String, path : String, failure : String) : Nil
      result = Shell.run("sudo", ["-n", Paths.helper, "outside-vm-disk", action, vm, path], timeout: TIMEOUT)
      return if result.success?
      detail = result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")) || "exit #{result.exit_code}"
      raise Error.new("#{failure}: #{detail}")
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
