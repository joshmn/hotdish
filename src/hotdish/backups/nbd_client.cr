require "socket"
require "./backups"

module Hotdish
  module Backups
    class NbdClient
      SERVER_MAGIC   = 0x4e42444d41474943_u64
      OPTION_MAGIC   = 0x49484156454f5054_u64
      REPLY_MAGIC    =    0x3e889045565a9_u64
      REQUEST_MAGIC  =         0x25609513_u32
      RESPONSE_MAGIC =         0x67446698_u32
      OPTION_GO      =                  7_u32
      REPLY_ACK      =                  1_u32
      REPLY_INFO     =                  3_u32
      FIXED_NEWSTYLE =                  1_u16
      NO_ZEROES      =                  2_u16
      COMMAND_READ   =                  0_u16
      COMMAND_CLOSE  =                  2_u16
      MAX_READ       = 16 * 1024 * 1024
      MAX_REPLY      = 65_536
      READ_TIMEOUT   = 5.minutes

      getter size : Int64 = 0_i64
      @handle = 0_u64
      @socket : UNIXSocket

      def self.open(path : String, export_name : String, & : NbdClient -> T) : T forall T
        client = new(path, export_name)
        begin
          yield client
        ensure
          client.close
        end
      end

      def self.connect(path : String, export_name : String) : UNIXSocket
        UNIXSocket.new(path)
      rescue ex : IO::Error
        raise Error.new("couldn't connect to the disk export #{export_name}: #{ex.message}")
      end

      def initialize(path : String, export_name : String)
        @socket = self.class.connect(path, export_name)
        @socket.read_timeout = READ_TIMEOUT
        @socket.write_timeout = READ_TIMEOUT
        @socket.sync = false
        begin
          negotiate(export_name)
        rescue ex : IO::Error
          @socket.close
          raise Error.new("lost the connection to the disk export #{export_name}: #{ex.message}")
        rescue ex
          @socket.close
          raise ex
        end
      end

      def read(offset : Int64, into : Bytes) : Nil
        raise Error.new("tried to read past the end of the disk export") if offset < 0 || offset + into.size > @size
        done = 0
        while done < into.size
          count = {into.size - done, MAX_READ}.min
          read_once(offset + done, into[done, count])
          done += count
        end
      rescue ex : IO::Error
        raise Error.new("lost the connection to the disk export: #{ex.message}")
      end

      def close : Nil
        request(COMMAND_CLOSE, 0_i64, 0)
      rescue IO::Error
      ensure
        @socket.close
      end

      private def read_once(offset : Int64, into : Bytes) : Nil
        handle = request(COMMAND_READ, offset, into.size)
        raise Error.new("the disk export sent something that isn't a reply") unless take(UInt32) == RESPONSE_MAGIC
        code = take(UInt32)
        raise Error.new("the disk export answered a different request") unless take(UInt64) == handle
        raise Error.new("the disk export couldn't read #{into.size} bytes at #{offset} (error #{code})") unless code == 0
        @socket.read_fully(into)
      end

      private def request(command : UInt16, offset : Int64, length : Int32) : UInt64
        @handle += 1
        put(REQUEST_MAGIC)
        put(0_u16)
        put(command)
        put(@handle)
        put(offset.to_u64)
        put(length.to_u32)
        @socket.flush
        @handle
      end

      private def negotiate(export_name : String) : Nil
        raise Error.new("the disk export isn't an NBD server") unless take(UInt64) == SERVER_MAGIC && take(UInt64) == OPTION_MAGIC
        flags = take(UInt16)
        raise Error.new("the disk export speaks an NBD version that's too old") unless flags & FIXED_NEWSTYLE != 0
        put((flags & (FIXED_NEWSTYLE | NO_ZEROES)).to_u32)
        put(OPTION_MAGIC)
        put(OPTION_GO)
        put((4 + export_name.bytesize + 2).to_u32)
        put(export_name.bytesize.to_u32)
        @socket.write(export_name.to_slice)
        put(0_u16)
        @socket.flush
        loop do
          raise Error.new("the disk export sent an option reply that makes no sense") unless take(UInt64) == REPLY_MAGIC && take(UInt32) == OPTION_GO
          kind = take(UInt32)
          length = take(UInt32)
          raise Error.new("the disk export sent an option reply that's too long") if length > MAX_REPLY
          payload = Bytes.new(length)
          @socket.read_fully(payload)
          case kind
          when REPLY_ACK then break
          when REPLY_INFO
            next unless payload.size >= 12 && IO::ByteFormat::BigEndian.decode(UInt16, payload[0, 2]) == 0
            @size = IO::ByteFormat::BigEndian.decode(UInt64, payload[2, 8]).to_i64
          else
            raise Error.new("the disk export refused #{export_name}: #{String.new(payload).scrub.presence || "error #{kind}"}")
          end
        end
        raise Error.new("the disk export didn't say how big the disk is") unless @size > 0
      end

      private def take(type : T.class) : T forall T
        @socket.read_bytes(type, IO::ByteFormat::BigEndian)
      end

      private def put(value : Int) : Nil
        @socket.write_bytes(value, IO::ByteFormat::BigEndian)
      end
    end
  end
end
