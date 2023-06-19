require "../descriptors"
require "../host"

@[Link("util")]
lib LibLocalPty
  fun openpty(master : LibC::Int*, slave : LibC::Int*, name : LibC::Char*, termp : Void*, winp : Void*) : LibC::Int
end

module Hotdish
  class LocalHost < Host
    class SerialSession < IO
      GRACE = 2.seconds

      def self.open(command : String, args : Array(String)) : SerialSession
        master_fd = 0
        slave_fd = 0
        raise Host::Error.new("couldn't allocate a pty") unless LibLocalPty.openpty(pointerof(master_fd), pointerof(slave_fd), Pointer(LibC::Char).null, Pointer(Void).null, Pointer(Void).null) == 0
        Hotdish.set_blocking(master_fd, false)
        master = IO::FileDescriptor.new(master_fd)
        slave = IO::FileDescriptor.new(slave_fd)
        master.close_on_exec = true
        slave.close_on_exec = true
        begin
          slave.raw!
          process = Process.new(command, args, input: slave, output: slave, error: slave)
          new(master, process)
        rescue error
          master.close
          raise Host::Error.new("couldn't start #{command}: #{error.message}")
        ensure
          slave.close
        end
      end

      def initialize(@master : IO::FileDescriptor, @process : Process)
        @closed = false
        @exited = false
      end

      def closed? : Bool
        @closed
      end

      def read(slice : Bytes) : Int32
        return 0 if closed?
        @master.read(slice)
      rescue IO::Error
        0
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("serial session is closed") if closed?
        @master.write(slice)
        @master.flush
      end

      def close : Nil
        return if @closed
        @closed = true
        @master.close unless @master.closed?
        process = @process
        spawn do
          finished = Channel(Nil).new
          spawn do
            process.wait rescue nil
            @exited = true
            finished.send(nil)
          end
          select
          when finished.receive
          when timeout(GRACE)
            process.terminate rescue nil
            finished.receive
          end
        end
      end

      def exited? : Bool
        @exited
      end
    end
  end
end
