require "html"
require "./errors"

module Hotdish
  module Auth
    module QR
      class TooLong < Error
      end

      record Version, number : Int32, total_codewords : Int32, ec_per_block : Int32, short_blocks : Int32, short_data : Int32, long_blocks : Int32, remainder_bits : Int32, alignment : Array(Int32) do
        def size : Int32
          number * 4 + 17
        end

        def data_codewords : Int32
          short_blocks * short_data + long_blocks * (short_data + 1)
        end

        def count_bits : Int32
          number >= 10 ? 16 : 8
        end

        def capacity : Int32
          (data_codewords * 8 - 4 - count_bits) // 8
        end
      end

      VERSIONS = [
        Version.new(1, 26, 10, 1, 16, 0, 0, [] of Int32),
        Version.new(2, 44, 16, 1, 28, 0, 7, [6, 18]),
        Version.new(3, 70, 26, 1, 44, 0, 7, [6, 22]),
        Version.new(4, 100, 18, 2, 32, 0, 7, [6, 26]),
        Version.new(5, 134, 24, 2, 43, 0, 7, [6, 30]),
        Version.new(6, 172, 16, 4, 27, 0, 7, [6, 34]),
        Version.new(7, 196, 18, 4, 31, 0, 0, [6, 22, 38]),
        Version.new(8, 242, 22, 2, 38, 2, 0, [6, 24, 42]),
        Version.new(9, 292, 22, 3, 36, 2, 0, [6, 26, 46]),
        Version.new(10, 346, 26, 4, 43, 1, 0, [6, 28, 50]),
      ]

      QUIET_ZONE = 4

      def self.max_bytes : Int32
        VERSIONS.last.capacity
      end

      def self.encode(text : String) : Array(Array(Bool))
        data = text.to_slice
        version = VERSIONS.find { |candidate| candidate.capacity >= data.size }
        raise TooLong.new("text is too long for a qr code") unless version
        codewords = interleave(version, data_codewords(version, data))
        Matrix.new(version, codewords).build
      end

      def self.svg(text : String, label : String = "QR code") : String
        modules = encode(text)
        size = modules.size
        span = size + QUIET_ZONE * 2
        path = String.build do |io|
          modules.each_with_index do |row, y|
            x = 0
            while x < size
              if row[x]
                start = x
                while x < size && row[x]
                  x += 1
                end
                io << "M" << (start + QUIET_ZONE) << " " << (y + QUIET_ZONE) << "h" << (x - start) << "v1h-" << (x - start) << "z"
              else
                x += 1
              end
            end
          end
        end
        %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{span} #{span}" width="224" height="224" shape-rendering="crispEdges" role="img" aria-label="#{HTML.escape(label)}"><rect width="#{span}" height="#{span}" fill="#ffffff"/><path d="#{path}" fill="#000000"/></svg>)
      end

      def self.data_codewords(version : Version, data : Bytes) : Bytes
        bits = BitBuffer.new
        bits.append(0b0100, 4)
        bits.append(data.size, version.count_bits)
        data.each { |byte| bits.append(byte.to_i, 8) }
        capacity_bits = version.data_codewords * 8
        bits.append(0, Math.min(4, capacity_bits - bits.size))
        bits.append(0, (8 - bits.size % 8) % 8)
        pad = [0xEC, 0x11]
        index = 0
        while bits.size < capacity_bits
          bits.append(pad[index % 2], 8)
          index += 1
        end
        bits.to_bytes
      end

      def self.interleave(version : Version, data : Bytes) : Bytes
        blocks = [] of Bytes
        offset = 0
        version.short_blocks.times do
          blocks << data[offset, version.short_data]
          offset += version.short_data
        end
        version.long_blocks.times do
          blocks << data[offset, version.short_data + 1]
          offset += version.short_data + 1
        end
        ecc = blocks.map { |block| ReedSolomon.remainder(block, version.ec_per_block) }
        out = IO::Memory.new
        longest = blocks.max_of(&.size)
        longest.times do |index|
          blocks.each { |block| out.write_byte(block[index]) if index < block.size }
        end
        version.ec_per_block.times do |index|
          ecc.each { |block| out.write_byte(block[index]) }
        end
        out.to_slice.dup
      end

      class BitBuffer
        getter size : Int32 = 0
        @bits = [] of Bool

        def append(value : Int, count : Int32) : Nil
          (count - 1).downto(0) do |index|
            @bits << (((value >> index) & 1) == 1)
          end
          @size += count
        end

        def to_bytes : Bytes
          bytes = Bytes.new(@size // 8)
          bytes.size.times do |index|
            value = 0
            8.times { |bit| value = (value << 1) | (@bits[index * 8 + bit] ? 1 : 0) }
            bytes[index] = value.to_u8
          end
          bytes
        end
      end

      module ReedSolomon
        EXP = begin
          table = Array(Int32).new(512, 0)
          value = 1
          255.times do |index|
            table[index] = value
            value <<= 1
            value ^= 0x11D if value >= 256
          end
          (255...512).each { |index| table[index] = table[index - 255] }
          table
        end

        LOG = begin
          table = Array(Int32).new(256, 0)
          255.times { |index| table[EXP[index]] = index }
          table
        end

        def self.multiply(a : Int32, b : Int32) : Int32
          return 0 if a == 0 || b == 0
          EXP[LOG[a] + LOG[b]]
        end

        def self.generator(degree : Int32) : Array(Int32)
          poly = [1]
          degree.times do |index|
            next_poly = Array(Int32).new(poly.size + 1, 0)
            poly.each_with_index do |coefficient, position|
              next_poly[position] ^= coefficient
              next_poly[position + 1] ^= multiply(coefficient, EXP[index])
            end
            poly = next_poly
          end
          poly
        end

        def self.remainder(data : Bytes, degree : Int32) : Bytes
          gen = generator(degree)
          work = Array(Int32).new(degree, 0)
          data.each do |byte|
            factor = byte.to_i ^ work.shift
            work << 0
            degree.times do |index|
              work[index] ^= multiply(gen[index + 1], factor)
            end
          end
          Bytes.new(degree) { |index| work[index].to_u8 }
        end
      end

      class Matrix
        MASKS = 8

        @size : Int32
        @modules : Array(Array(Bool))
        @reserved : Array(Array(Bool))

        def initialize(@version : Version, @codewords : Bytes)
          @size = @version.size
          @modules = Array.new(@size) { Array.new(@size, false) }
          @reserved = Array.new(@size) { Array.new(@size, false) }
        end

        def build : Array(Array(Bool))
          draw_function_patterns
          place_codewords
          best_mask = 0
          best_penalty = Int32::MAX
          MASKS.times do |mask|
            apply_mask(mask)
            draw_format(mask)
            penalty = penalty_score
            if penalty < best_penalty
              best_penalty = penalty
              best_mask = mask
            end
            apply_mask(mask)
          end
          apply_mask(best_mask)
          draw_format(best_mask)
          @modules
        end

        def format_bits(mask : Int32) : Int32
          data = mask
          remainder = data
          10.times { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
          ((data << 10) | remainder) ^ 0x5412
        end

        def version_bits : Int32
          remainder = @version.number
          12.times { remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1F25) }
          (@version.number << 12) | remainder
        end

        private def set_function(x : Int32, y : Int32, dark : Bool) : Nil
          @modules[y][x] = dark
          @reserved[y][x] = true
        end

        private def draw_function_patterns : Nil
          @size.times do |index|
            set_function(6, index, index.even?)
            set_function(index, 6, index.even?)
          end
          draw_finder(3, 3)
          draw_finder(@size - 4, 3)
          draw_finder(3, @size - 4)
          centers = @version.alignment
          last = centers.size - 1
          centers.each_with_index do |center_y, row|
            centers.each_with_index do |center_x, col|
              next if (row == 0 && col == 0) || (row == 0 && col == last) || (row == last && col == 0)
              draw_alignment(center_x, center_y)
            end
          end
          draw_format(0)
          draw_version if @version.number >= 7
        end

        private def draw_finder(cx : Int32, cy : Int32) : Nil
          (-4..4).each do |offset_y|
            (-4..4).each do |offset_x|
              x = cx + offset_x
              y = cy + offset_y
              next unless x >= 0 && x < @size && y >= 0 && y < @size
              distance = Math.max(offset_x.abs, offset_y.abs)
              set_function(x, y, distance != 2 && distance != 4)
            end
          end
        end

        private def draw_alignment(cx : Int32, cy : Int32) : Nil
          (-2..2).each do |offset_y|
            (-2..2).each do |offset_x|
              set_function(cx + offset_x, cy + offset_y, Math.max(offset_x.abs, offset_y.abs) != 1)
            end
          end
        end

        private def draw_format(mask : Int32) : Nil
          bits = format_bits(mask)
          bit = ->(index : Int32) { ((bits >> index) & 1) == 1 }
          6.times { |index| set_function(8, index, bit.call(index)) }
          set_function(8, 7, bit.call(6))
          set_function(8, 8, bit.call(7))
          set_function(7, 8, bit.call(8))
          (9..14).each { |index| set_function(14 - index, 8, bit.call(index)) }
          8.times { |index| set_function(@size - 1 - index, 8, bit.call(index)) }
          (8..14).each { |index| set_function(8, @size - 15 + index, bit.call(index)) }
          set_function(8, @size - 8, true)
        end

        private def draw_version : Nil
          bits = version_bits
          18.times do |index|
            dark = ((bits >> index) & 1) == 1
            a = @size - 11 + index % 3
            b = index // 3
            set_function(a, b, dark)
            set_function(b, a, dark)
          end
        end

        private def place_codewords : Nil
          total_bits = @codewords.size * 8
          index = 0
          right = @size - 1
          while right >= 1
            right = 5 if right == 6
            @size.times do |vertical|
              2.times do |offset|
                x = right - offset
                upward = ((right + 1) & 2) == 0
                y = upward ? @size - 1 - vertical : vertical
                next if @reserved[y][x]
                if index < total_bits
                  @modules[y][x] = ((@codewords[index >> 3] >> (7 - (index & 7))) & 1) == 1
                  index += 1
                end
              end
            end
            right -= 2
          end
        end

        private def apply_mask(mask : Int32) : Nil
          @size.times do |y|
            @size.times do |x|
              next if @reserved[y][x]
              invert = case mask
                       when 0 then (x + y) % 2 == 0
                       when 1 then y % 2 == 0
                       when 2 then x % 3 == 0
                       when 3 then (x + y) % 3 == 0
                       when 4 then (x // 3 + y // 2) % 2 == 0
                       when 5 then x * y % 2 + x * y % 3 == 0
                       when 6 then (x * y % 2 + x * y % 3) % 2 == 0
                       else        ((x + y) % 2 + x * y % 3) % 2 == 0
                       end
              @modules[y][x] = !@modules[y][x] if invert
            end
          end
        end

        private def penalty_score : Int32
          penalty = 0
          lines = [] of Array(Bool)
          @size.times do |index|
            lines << @modules[index]
            lines << Array.new(@size) { |position| @modules[position][index] }
          end
          lines.each do |line|
            penalty += run_penalty(line)
            penalty += finder_penalty(line)
          end
          (0...@size - 1).each do |y|
            (0...@size - 1).each do |x|
              color = @modules[y][x]
              penalty += 3 if color == @modules[y][x + 1] && color == @modules[y + 1][x] && color == @modules[y + 1][x + 1]
            end
          end
          dark = @modules.sum(&.count(true))
          total = @size * @size
          penalty += ((dark * 20 - total * 10).abs + total - 1) // total * 10 - 10
          penalty
        end

        private def run_penalty(line : Array(Bool)) : Int32
          penalty = 0
          run = 1
          (1...line.size).each do |index|
            if line[index] == line[index - 1]
              run += 1
            else
              penalty += run - 2 if run >= 5
              run = 1
            end
          end
          penalty += run - 2 if run >= 5
          penalty
        end

        private def finder_penalty(line : Array(Bool)) : Int32
          penalty = 0
          patterns = [
            [true, false, true, true, true, false, true, false, false, false, false],
            [false, false, false, false, true, false, true, true, true, false, true],
          ]
          (0..line.size - 11).each do |start|
            patterns.each do |pattern|
              penalty += 40 if pattern.each_with_index.all? { |value, offset| line[start + offset] == value }
            end
          end
          penalty
        end
      end
    end
  end
end
