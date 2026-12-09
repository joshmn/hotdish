require "json"
require "digest/sha256"
require "file_utils"

module Hotdish
  module HostTypes
    record PanelInstalled, message : String, log : String = "" do
      include JSON::Serializable
    end
  end

  class PanelInbox
    MAX_BYTES   = 2_i64 * 1024 * 1024 * 1024 + 2_i64 * 1024 * 1024
    CHUNK_BYTES = 4 * 1024 * 1024
    ID_FORMAT   = /\A[a-f0-9]{16,64}\z/

    class Error < Exception
    end

    getter dir : String

    def initialize(@dir : String)
    end

    def start(upload_id : String, size_bytes : Int64) : Int64
      id = check_id(upload_id)
      raise Error.new("the panel bundle can't be empty") if size_bytes <= 0
      raise Error.new("the panel bundle is bigger than the #{MAX_BYTES // (1024 * 1024)} MiB this host takes") if size_bytes > MAX_BYTES
      Dir.mkdir_p(@dir, 0o700)
      File.chmod(@dir, 0o700)
      Dir.each_child(@dir) do |entry|
        File.delete?(File.join(@dir, entry)) unless entry.starts_with?(id)
      end
      meta = meta_path(id)
      if File.exists?(meta) && File.read(meta).strip.to_i64? == size_bytes
        return File.exists?(part_path(id)) ? File.size(part_path(id)).to_i64 : 0_i64
      end
      File.delete?(part_path(id))
      File.write(meta, size_bytes.to_s, perm: 0o600)
      File.open(part_path(id), "w", 0o600) { }
      0_i64
    end

    def chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      id = check_id(upload_id)
      raise Error.new("a chunk can be at most #{CHUNK_BYTES} bytes") if data.size > CHUNK_BYTES
      size = expected_size(id)
      part = part_path(id)
      info = File.info?(part, follow_symlinks: false) || raise Error.new("the partial bundle is gone, start again")
      raise Error.new("the partial bundle isn't a regular file") unless info.file?
      current = info.size.to_i64
      return current if offset < current && offset + data.size <= current
      raise Error.new("this host has #{current} bytes of the bundle, so the next chunk has to start there, not at #{offset}") unless offset == current
      raise Error.new("that chunk goes past the #{size} bytes the bundle said it had") if current + data.size > size
      File.open(part, "a") { |file| file.write(data) }
      current + data.size
    end

    def finish(upload_id : String, sha256 : String) : String
      id = check_id(upload_id)
      size = expected_size(id)
      part = part_path(id)
      actual_size = File.exists?(part) ? File.size(part).to_i64 : 0_i64
      unless actual_size == size
        abort(id)
        raise Error.new("this host got #{actual_size} of #{size} bytes of the panel bundle, so it was thrown away")
      end
      digest = Digest::SHA256.new
      File.open(part) do |file|
        buffer = Bytes.new(1024 * 1024)
        while (count = file.read(buffer)) > 0
          digest.update(buffer[0, count])
        end
      end
      actual = digest.hexfinal
      unless actual == sha256.strip.downcase
        abort(id)
        raise Error.new("the panel bundle's sha256 is #{actual}, not #{sha256.strip.downcase}, so it was thrown away")
      end
      bundle = bundle_path(id)
      File.rename(part, bundle)
      File.delete?(meta_path(id))
      bundle
    end

    def abort(upload_id : String) : Nil
      id = check_id(upload_id)
      File.delete?(part_path(id))
      File.delete?(meta_path(id))
      File.delete?(bundle_path(id))
    end

    def bundle_path(id : String) : String
      File.join(@dir, "#{id}.bundle")
    end

    private def part_path(id : String) : String
      File.join(@dir, "#{id}.part")
    end

    private def meta_path(id : String) : String
      File.join(@dir, "#{id}.size")
    end

    private def expected_size(id : String) : Int64
      meta = meta_path(id)
      raise Error.new("that panel bundle isn't open on this host, start again") unless File.exists?(meta)
      File.read(meta).strip.to_i64? || raise Error.new("the panel bundle's size record is broken, start again")
    end

    private def check_id(upload_id : String) : String
      raise Error.new("that isn't a panel bundle id") unless ID_FORMAT.matches?(upload_id)
      upload_id
    end
  end
end
