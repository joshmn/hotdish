require "../descriptors"
require "./realtime"

@[Link("util")]
lib LibUtil
  struct Winsize
    rows : UInt16
    cols : UInt16
    xpixel : UInt16
    ypixel : UInt16
  end

  fun forkpty(master : Int32*, name : UInt8*, termp : Void*, winp : Winsize*) : Int32
  fun ioctl(fd : Int32, request : UInt64, ...) : Int32
end

module Hotdish
  module Realtime
    class Pty
      {% if flag?(:darwin) %}
        TIOCSWINSZ = 0x80087467_u64
        TIOCGWINSZ = 0x40087468_u64
      {% else %}
        TIOCSWINSZ = 0x5414_u64
        TIOCGWINSZ = 0x5413_u64
      {% end %}

      class SpawnError < Error
      end

      getter pid : Int32
      getter io : IO::FileDescriptor
      @exit_code : Int32? = nil
      @mutex = Mutex.new

      def self.spawn(argv : Array(String), env : Hash(String, String) = {} of String => String, cols : Int32 = 80, rows : Int32 = 24) : Pty
        raise SpawnError.new("no command to run") if argv.empty?
        full = env.empty? ? argv : ["env"] + env.map { |key, value| "#{key}=#{value}" } + argv
        full.each { |part| raise SpawnError.new("an argument has a null byte in it") if part.includes?('\0') }
        pointers = Array(UInt8*).new(full.size + 1)
        full.each { |part| pointers << part.to_unsafe }
        pointers << Pointer(UInt8).null
        size = LibUtil::Winsize.new(rows: clamp(rows), cols: clamp(cols), xpixel: 0_u16, ypixel: 0_u16)
        master = 0
        status_reader, status_writer = IO.pipe
        status_fd = status_writer.fd
        failure = 1_u8
        blocked = uninitialized LibC::SigsetT
        previous = uninitialized LibC::SigsetT
        LibC.sigfillset(pointerof(blocked))
        LibC.pthread_sigmask(LibC::SIG_SETMASK, pointerof(blocked), pointerof(previous))
        pid = LibUtil.forkpty(pointerof(master), nil, nil, pointerof(size))
        if pid == 0
          dfl = Proc(Int32, Void).new(Pointer(Void).null, Pointer(Void).null)
          1.upto(31) { |signal| LibC.signal(signal, dfl) }
          LibC.sigemptyset(pointerof(blocked))
          LibC.pthread_sigmask(LibC::SIG_SETMASK, pointerof(blocked), Pointer(LibC::SigsetT).null)
          LibC.execvp(pointers[0], pointers.to_unsafe)
          LibC.write(status_fd, pointerof(failure), 1)
          LibC._exit(127)
        end
        LibC.pthread_sigmask(LibC::SIG_SETMASK, pointerof(previous), Pointer(LibC::SigsetT).null)
        if pid < 0
          status_reader.close
          status_writer.close
          raise SpawnError.new("couldn't fork a pty: #{Errno.value.message}")
        end
        status_writer.close
        LibC.fcntl(master, LibC::F_SETFD, LibC::FD_CLOEXEC)
        Hotdish.set_blocking(master, false)
        io = IO::FileDescriptor.new(master)
        io.sync = true
        pty = new(pid, io, full)
        status_reader.read_timeout = 10.seconds
        begin
          if status_reader.read(Bytes.new(1)) > 0
            pty.terminate(500.milliseconds)
            raise SpawnError.new("couldn't run #{argv.first}")
          end
        rescue IO::TimeoutError
          pty.terminate(500.milliseconds)
          raise SpawnError.new("#{argv.first} didn't start within 10 seconds")
        ensure
          status_reader.close
        end
        pty
      end

      protected def self.clamp(value : Int32) : UInt16
        value.clamp(1, 1000).to_u16
      end

      def initialize(@pid : Int32, @io : IO::FileDescriptor, @keepalive : Array(String))
        @reaped = Crystal::System::SignalChildHandler.wait(@pid)
      end

      def resize(cols : Int32, rows : Int32) : Nil
        return if @io.closed?
        size = LibUtil::Winsize.new(rows: Pty.clamp(rows), cols: Pty.clamp(cols), xpixel: 0_u16, ypixel: 0_u16)
        LibUtil.ioctl(@io.fd, TIOCSWINSZ, pointerof(size))
      end

      def size : {Int32, Int32}
        size = LibUtil::Winsize.new
        LibUtil.ioctl(@io.fd, TIOCGWINSZ, pointerof(size))
        {size.cols.to_i32, size.rows.to_i32}
      end

      def poll_exit : Int32?
        @mutex.synchronize do
          return @exit_code if @exit_code
          select
          when status = @reaped.receive?
            @exit_code = status ? decode(status) : -1
          else
            nil
          end
        end
      end

      def exited? : Bool
        !poll_exit.nil?
      end

      def wait(timeout : Time::Span? = nil) : Int32?
        code = poll_exit
        return code if code
        status = if timeout
                   select
                   when value = @reaped.receive?
                     value
                   when timeout(timeout)
                     return
                   end
                 else
                   @reaped.receive?
                 end
        @mutex.synchronize { @exit_code ||= status ? decode(status) : -1 }
      end

      def kill(signal : Signal = Signal::HUP) : Nil
        return if exited?
        LibC.kill(-@pid, signal.value) == 0 || LibC.kill(@pid, signal.value)
        nil
      end

      def terminate(grace : Time::Span = 2.seconds) : Int32?
        @io.close unless @io.closed?
        kill(Signal::HUP)
        code = wait(grace)
        return code if code
        kill(Signal::KILL)
        wait(grace)
      end

      private def decode(status : Int32) : Int32
        signal = status & 0x7f
        signal == 0 ? (status >> 8) & 0xff : 128 + signal
      end
    end
  end
end
