module Hotdish
  module Realtime
    class Utf8Buffer
      @carry = Bytes.empty

      def feed(bytes : Bytes) : String
        data = if @carry.empty?
                 bytes
               else
                 joined = Bytes.new(@carry.size + bytes.size)
                 @carry.copy_to(joined)
                 bytes.copy_to(joined + @carry.size)
                 joined
               end
        cut = complete_length(data)
        @carry = data[cut, data.size - cut].dup
        String.new(data[0, cut]).scrub
      end

      def flush : String
        rest = @carry
        @carry = Bytes.empty
        rest.empty? ? "" : String.new(rest).scrub
      end

      def pending : Int32
        @carry.size
      end

      private def complete_length(data : Bytes) : Int32
        size = data.size
        1.upto(Math.min(3, size)) do |back|
          byte = data[size - back]
          return size if byte < 0x80_u8
          next if byte < 0xC0_u8
          needed = if byte >= 0xF0_u8
                     4
                   elsif byte >= 0xE0_u8
                     3
                   else
                     2
                   end
          return back < needed ? size - back : size
        end
        size
      end
    end
  end
end
