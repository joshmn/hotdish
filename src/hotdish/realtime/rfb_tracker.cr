module Hotdish
  module Realtime
    class RfbClientTracker
      enum Phase
        Version
        SecurityType
        VncResponse
        ClientInit
        Messages
        Opaque
      end

      MAX_MESSAGE   = 1_048_576
      KEY_EVENT     =      4_u8
      POINTER_EVENT =      5_u8

      getter phase : Phase = Phase::Version
      getter version_minor : Int32 = 0

      def initialize
        @buffer = [] of UInt8
      end

      def feed(bytes : Bytes) : Bool
        return true if @phase.opaque?
        @buffer.concat(bytes)
        activity = false
        loop do
          case @phase
          in .version?
            break if @buffer.size < 12
            version = String.new(Bytes.new(12) { |index| @buffer[index] })
            minor = version[8, 3].to_i? if version.starts_with?("RFB ") && version.size >= 11
            if minor && minor >= 7
              @version_minor = minor
              drop(12)
              @phase = Phase::SecurityType
            else
              @phase = Phase::Opaque
            end
          in .security_type?
            break if @buffer.empty?
            type = @buffer[0]
            drop(1)
            @phase = case type
                     when 1 then Phase::ClientInit
                     when 2 then Phase::VncResponse
                     else        Phase::Opaque
                     end
          in .vnc_response?
            break if @buffer.size < 16
            drop(16)
            @phase = Phase::ClientInit
          in .client_init?
            break if @buffer.empty?
            drop(1)
            @phase = Phase::Messages
          in .messages?
            break if @buffer.empty?
            size = message_size
            break if size == 0
            if size < 0 || size > MAX_MESSAGE
              @phase = Phase::Opaque
              next
            end
            break if @buffer.size < size
            activity = true if @buffer[0] == KEY_EVENT || @buffer[0] == POINTER_EVENT
            drop(size)
          in .opaque?
            @buffer.clear
            return true
          end
        end
        activity
      end

      private def drop(count : Int32) : Nil
        @buffer.shift(count)
      end

      private def message_size : Int32
        kind = @buffer[0]
        case kind
        when 0_u8 then 20
        when 2_u8
          return 0 if @buffer.size < 4
          4 + 4 * u16(2)
        when 3_u8 then 10
        when 4_u8 then 8
        when 5_u8 then 6
        when 6_u8
          return 0 if @buffer.size < 8
          8 + u32(4)
        when 150_u8 then 10
        when 248_u8
          return 0 if @buffer.size < 9
          9 + @buffer[8].to_i
        when 250_u8 then 4
        when 251_u8
          return 0 if @buffer.size < 8
          8 + 16 * @buffer[6].to_i
        when 255_u8
          return 0 if @buffer.size < 2
          case @buffer[1]
          when 0_u8 then 12
          when 1_u8 then 4
          else           -1
          end
        else
          -1
        end
      end

      private def u16(at : Int32) : Int32
        (@buffer[at].to_i << 8) | @buffer[at + 1].to_i
      end

      private def u32(at : Int32) : Int32
        (@buffer[at].to_i << 24) | (@buffer[at + 1].to_i << 16) | (@buffer[at + 2].to_i << 8) | @buffer[at + 3].to_i
      end
    end
  end
end
