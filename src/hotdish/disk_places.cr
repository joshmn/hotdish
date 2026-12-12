require "json"
require "./paths"

module Hotdish
  record DiskPlace, target : String, source : String, path : String, bytes : Int64, stays : Bool = false do
    include JSON::Serializable
  end

  module DiskPlaces
    NAME = /\A[a-z][a-z0-9-]{0,62}\z/

    class Error < Exception
    end

    def self.dir : String
      File.join(Paths.host, "imports")
    end

    def self.file(name : String) : String
      raise Error.new("#{name} isn't a valid VM name") unless NAME.matches?(name)
      File.join(dir, "#{name}.json")
    end

    def self.for(name : String) : Array(DiskPlace)
      return [] of DiskPlace unless NAME.matches?(name) && File.exists?(file(name))
      Array(DiskPlace).from_json(File.read(file(name)))
    rescue error : JSON::ParseException
      raise Error.new("couldn't read #{file(name)}, which says where #{name}'s disks are: #{error.message}")
    end

    def self.save(name : String, places : Array(DiskPlace)) : Nil
      return forget(name) if places.empty?
      Dir.mkdir_p(dir)
      staged = "#{file(name)}.new"
      File.write(staged, places.to_json, perm: 0o600)
      File.rename(staged, file(name))
    end

    def self.forget(name : String) : Nil
      File.delete?(file(name))
    end

    def self.path(name : String, path : String) : String
      self.for(name).find { |place| place.path == path }.try(&.source) || path
    end

    def self.home(name : String, source : String) : String
      self.for(name).find { |place| place.source == source }.try(&.path) || source
    end

    def self.outside?(name : String, source : String) : Bool
      self.for(name).any? { |place| place.source == source }
    end

    def self.update(name : String, source : String, & : DiskPlace -> DiskPlace?) : Nil
      save(name, self.for(name).compact_map { |place| place.source == source ? yield(place) : place })
    end
  end
end
