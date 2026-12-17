require "./scratch_space/claims"
require "./backups"
require "./disk"
require "./domain_xml"
require "./qcow2_stream"

module Hotdish
  module Backups
    module ScratchSpace
      FLOOR           = 2_i64 * GIB
      STREAM_HEADROOM = 4_i64 * GIB
      SLACK           = 64_i64 * 1024 * 1024

      record Claim, bytes : Int64, files : Array(String)

      def self.full_copy(virtual_size : Int64, used : Int64?) : Int64
        return virtual_size unless used
        {virtual_size, padded(used)}.min
      end

      def self.padded(bytes : Int64) : Int64
        bytes + bytes // 50 + SLACK
      end

      def self.used_bytes(domain_xml : String, targets : Array(String)) : Int64?
        paths = targets.flat_map { |target| DomainXml.layers(domain_xml, target) }.uniq!
        return nil if paths.empty?
        result = Shell.run("du", ["-B1", "--"] + paths, env: {"LC_ALL" => "C"}, timeout: 30.seconds)
        return nil unless result.success?
        sizes = result.stdout.lines.compact_map(&.partition('\t')[0].strip.to_i64?)
        sizes.size == paths.size ? sizes.sum : nil
      end

      def self.claim(vm : String, bytes : Int64, files : Array(String), & : Int64 -> String) : Int64
        Hotdish.application.scratch.claim(vm, bytes, files) { |usable| yield usable }
      end

      def self.release(vm : String) : Nil
        Hotdish.application.scratch.release(vm)
      end

      def self.low? : Bool
        Disk.free_bytes(Paths.scratch) < FLOOR
      end
    end
  end
end
