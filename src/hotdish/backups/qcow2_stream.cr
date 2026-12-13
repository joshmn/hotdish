require "./backups"

module Hotdish
  module Backups
    class Qcow2Stream
      CLUSTER        = 65_536_i64
      L2_ENTRIES     =  8_192_i64
      L2_SPAN        = CLUSTER * L2_ENTRIES
      REFS_PER_BLOCK =                32_768_i64
      COPIED         = 0x8000_0000_0000_0000_u64
      READS_AS_ZERO  =                     1_u64
      READ_CLUSTERS  =                    16_i64

      enum Kind
        Data
        Zero
      end

      record Extent, start : Int64, length : Int64, kind : Kind do
        def finish : Int64
          start + length
        end
      end

      record Run, first : Int64, count : Int64, kind : Kind do
        def finish : Int64
          first + count
        end
      end

      alias Reader = Proc(Int64, Bytes, Nil)

      getter virtual_size : Int64
      getter runs : Array(Run)
      getter data_clusters : Int64
      getter size : Int64

      @l1_entries : Int64
      @l1_clusters : Int64
      @tables : Array(Int64)
      @refcount_blocks : Int64
      @refcount_table_clusters : Int64

      def initialize(@virtual_size : Int64, extents : Array(Extent), keep_zeros : Bool)
        raise Error.new("a disk can't be #{@virtual_size} bytes") unless @virtual_size > 0
        @runs = self.class.runs(extents, @virtual_size, keep_zeros)
        @data_clusters = @runs.sum(0_i64) { |run| run.kind.data? ? run.count : 0_i64 }
        @tables = self.class.tables(@runs)
        @l1_entries = self.class.divide_up(@virtual_size, L2_SPAN)
        @l1_clusters = self.class.divide_up(@l1_entries * 8, CLUSTER)
        fixed = 1_i64 + @l1_clusters + @tables.size + @data_clusters
        blocks = 1_i64
        table = 1_i64
        loop do
          wanted = self.class.divide_up(fixed + blocks + table, REFS_PER_BLOCK)
          wanted_table = self.class.divide_up(wanted * 8, CLUSTER)
          break if wanted == blocks && wanted_table == table
          blocks = wanted
          table = wanted_table
        end
        @refcount_blocks = blocks
        @refcount_table_clusters = table
        @size = (fixed + blocks + table) * CLUSTER
      end

      def self.divide_up(value : Int64, by : Int64) : Int64
        (value + by - 1) // by
      end

      def self.runs(extents : Array(Extent), virtual_size : Int64, keep_zeros : Bool) : Array(Run)
        result = [] of Run
        position = 0_i64
        extents.each do |extent|
          raise Error.new("the list of disk blocks is out of order") if extent.start < position || extent.length <= 0
          raise Error.new("the list of disk blocks runs past the end of the disk") if extent.finish > virtual_size
          position = extent.finish
          next if extent.kind.zero? && !keep_zeros
          add(result, extent.start // CLUSTER, divide_up(extent.finish, CLUSTER), extent.kind)
        end
        result
      end

      private def self.add(result : Array(Run), first : Int64, finish : Int64, kind : Kind) : Nil
        if (last = result.last?) && first < last.finish
          if kind.data? && last.kind.zero?
            result.pop
            push(result, Run.new(last.first, first - last.first, Kind::Zero)) if first > last.first
          else
            first = last.finish
          end
        end
        push(result, Run.new(first, finish - first, kind)) if finish > first
      end

      private def self.push(result : Array(Run), run : Run) : Nil
        last = result.last?
        if last && last.finish == run.first && last.kind == run.kind
          result[-1] = Run.new(last.first, last.count + run.count, last.kind)
        else
          result << run
        end
      end

      def self.tables(runs : Array(Run)) : Array(Int64)
        result = [] of Int64
        runs.each do |run|
          (run.first // L2_ENTRIES..(run.finish - 1) // L2_ENTRIES).each do |index|
            result << index unless result.last? == index
          end
        end
        result
      end

      def write(io : IO, reader : Reader, & : Int64 ->) : Nil
        write_header(io)
        write_refcount_table(io)
        write_refcount_blocks(io)
        write_l1(io)
        write_l2(io)
        written = @size - @data_clusters * CLUSTER
        yield written
        buffer = Bytes.new(READ_CLUSTERS * CLUSTER)
        @runs.each do |run|
          next unless run.kind.data?
          cluster = run.first
          while cluster < run.finish
            count = {run.finish - cluster, READ_CLUSTERS}.min
            chunk = buffer[0, count * CLUSTER]
            start = cluster * CLUSTER
            wanted = {chunk.size.to_i64, @virtual_size - start}.min
            reader.call(start, chunk[0, wanted])
            chunk[wanted..].fill(0_u8) if wanted < chunk.size
            io.write(chunk)
            cluster += count
            written += chunk.size
            yield written
          end
        end
      end

      private def refcount_table_at : Int64
        1_i64
      end

      private def refcount_blocks_at : Int64
        refcount_table_at + @refcount_table_clusters
      end

      private def l1_at : Int64
        refcount_blocks_at + @refcount_blocks
      end

      private def l2_at : Int64
        l1_at + @l1_clusters
      end

      private def data_at : Int64
        l2_at + @tables.size
      end

      private def write_header(io : IO) : Nil
        header = IO::Memory.new(CLUSTER)
        header.write("QFI".to_slice)
        header.write_byte(0xfb_u8)
        big(header, 3_u32)
        big(header, 0_u64)
        big(header, 0_u32)
        big(header, 16_u32)
        big(header, @virtual_size.to_u64)
        big(header, 0_u32)
        big(header, @l1_entries.to_u32)
        big(header, (l1_at * CLUSTER).to_u64)
        big(header, (refcount_table_at * CLUSTER).to_u64)
        big(header, @refcount_table_clusters.to_u32)
        big(header, 0_u32)
        big(header, 0_u64)
        3.times { big(header, 0_u64) }
        big(header, 4_u32)
        big(header, 104_u32)
        pad(header, CLUSTER)
        io.write(header.to_slice)
      end

      private def write_refcount_table(io : IO) : Nil
        table = IO::Memory.new
        @refcount_blocks.times { |index| big(table, ((refcount_blocks_at + index) * CLUSTER).to_u64) }
        pad(table, @refcount_table_clusters * CLUSTER)
        io.write(table.to_slice)
      end

      private def write_refcount_blocks(io : IO) : Nil
        left = @size // CLUSTER
        @refcount_blocks.times do
          block = IO::Memory.new(CLUSTER)
          used = {left, REFS_PER_BLOCK}.min
          used.times { big(block, 1_u16) }
          left -= used
          pad(block, CLUSTER)
          io.write(block.to_slice)
        end
      end

      private def write_l1(io : IO) : Nil
        entries = Slice(UInt64).new(@l1_entries, 0_u64)
        @tables.each_with_index { |index, position| entries[index] = COPIED | ((l2_at + position) * CLUSTER).to_u64 }
        table = IO::Memory.new
        entries.each { |entry| big(table, entry) }
        pad(table, @l1_clusters * CLUSTER)
        io.write(table.to_slice)
      end

      private def write_l2(io : IO) : Nil
        entries = Slice(UInt64).new(L2_ENTRIES, 0_u64)
        next_data = data_at
        position = 0
        @tables.each do |index|
          entries.fill(0_u64)
          table_first = index * L2_ENTRIES
          table_finish = table_first + L2_ENTRIES
          while run = @runs[position]?
            break if run.first >= table_finish
            from = {run.first, table_first}.max
            to = {run.finish, table_finish}.min
            (from...to).each do |cluster|
              if run.kind.data?
                entries[cluster - table_first] = COPIED | (next_data * CLUSTER).to_u64
                next_data += 1
              else
                entries[cluster - table_first] = READS_AS_ZERO
              end
            end
            break if run.finish > table_finish
            position += 1
          end
          table = IO::Memory.new(CLUSTER)
          entries.each { |entry| big(table, entry) }
          io.write(table.to_slice)
        end
      end

      private def big(io : IO, value : Int) : Nil
        io.write_bytes(value, IO::ByteFormat::BigEndian)
      end

      private def pad(io : IO::Memory, size : Int64) : Nil
        left = size - io.size
        io.write(Bytes.new(left)) if left > 0
      end
    end
  end
end
