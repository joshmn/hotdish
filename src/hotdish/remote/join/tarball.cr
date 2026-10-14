module Hotdish
  module Remote
    module Join
      module Tarball
        BLOCK = 512

        record Entry, name : String, mode : Int32, content : String

        def self.build(entries : Array(Entry), mtime : Int64 = Time.utc.to_unix) : Bytes
          io = IO::Memory.new
          entries.each do |entry|
            raise ArgumentError.new("tar names are limited to 99 bytes") if entry.name.bytesize > 99
            io.write(header(entry, mtime))
            io.write(entry.content.to_slice)
            pad(io, entry.content.bytesize)
          end
          io.write(Bytes.new(BLOCK * 2))
          io.to_slice
        end

        def self.header(entry : Entry, mtime : Int64) : Bytes
          block = Bytes.new(BLOCK)
          put(block, 0, entry.name)
          put(block, 100, octal(entry.mode, 7))
          put(block, 108, octal(0, 7))
          put(block, 116, octal(0, 7))
          put(block, 124, octal(entry.content.bytesize, 11))
          put(block, 136, octal(mtime, 11))
          put(block, 148, " " * 8)
          block[156] = '0'.ord.to_u8
          put(block, 257, "ustar")
          put(block, 263, "00")
          put(block, 265, "root")
          put(block, 297, "root")
          sum = block.sum(0) { |byte| byte.to_i }
          put(block, 148, "#{sum.to_s(8).rjust(6, '0')}\0 ")
          block
        end

        private def self.octal(value : Int, width : Int32) : String
          "#{value.to_s(8).rjust(width, '0')}\0"
        end

        private def self.put(block : Bytes, offset : Int32, text : String) : Nil
          text.to_slice.copy_to(block[offset, text.bytesize])
        end

        private def self.pad(io : IO, size : Int32) : Nil
          rest = size % BLOCK
          io.write(Bytes.new(BLOCK - rest)) unless rest == 0
        end
      end
    end
  end
end
