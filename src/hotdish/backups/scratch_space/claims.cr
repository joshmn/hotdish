module Hotdish
  module Backups
    module ScratchSpace
      class Claims
        @claims = {} of String => Claim
        @lock = Mutex.new

        def claim(vm : String, bytes : Int64, files : Array(String), & : Int64 -> String) : Int64
          @lock.synchronize do
            free = Disk.free_bytes(Paths.scratch)
            spoken_for = @claims.sum(0_i64) { |name, claim| name == vm ? 0_i64 : outstanding(claim) }
            usable = {free - spoken_for - FLOOR, 0_i64}.max
            raise CapacityError.new(yield usable) if usable < bytes
            @claims[vm] = Claim.new(bytes, files)
            usable
          end
        end

        def release(vm : String) : Nil
          @lock.synchronize { @claims.delete(vm) }
        end

        private def outstanding(claim : Claim) : Int64
          written = claim.files.sum(0_i64) { |path| File.info?(path).try(&.size) || 0_i64 }
          {claim.bytes - written, 0_i64}.max
        end
      end
    end
  end
end
