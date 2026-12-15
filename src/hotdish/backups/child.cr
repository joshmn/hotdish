require "./backups"

module Hotdish
  module Backups
    class Child
      TAIL_BYTES = 2048

      getter name : String
      getter process : Process
      @output : IO::FileDescriptor? = nil
      @tail = IO::Memory.new
      @done = Channel(Nil).new
      @status : Process::Status? = nil
      @stopped = false

      def initialize(@name : String, command : String, args : Array(String), input : Process::Stdio, output : Process::Stdio)
        target = output
        if output == Process::Redirect::Pipe
          @output, writer = IO.pipe
          target = writer
        end
        @process = begin
          Process.new(command, args, input: input, output: target, error: Process::Redirect::Pipe)
        rescue error
          @output.try(&.close)
          raise error
        ensure
          writer.try(&.close)
        end
        error = @process.error
        spawn(name: "child-#{@name}") do
          buffer = Bytes.new(2048)
          begin
            while (read = error.read(buffer)) > 0
              keep(buffer[0, read])
            end
          rescue IO::Error
          end
          @status = @process.wait
          @done.close
        end
      end

      def output : IO::FileDescriptor
        @output || raise Error.new("#{@name} doesn't write to a pipe")
      end

      def wait : Process::Status
        @done.receive? unless @done.closed?
        @status.not_nil!
      end

      def exited? : Bool
        !@status.nil?
      end

      def terminate : Nil
        return if exited?
        @stopped = true
        @process.terminate
      rescue RuntimeError | IO::Error | File::Error
      end

      def tail : String
        @tail.to_s.strip
      end

      def failure : Error?
        status = wait
        return nil if status.success?
        detail = tail.presence || "no output"
        Error.new("#{@name} failed (#{status.exit_reason.to_s.downcase.tr("_", " ")}, exit code #{status.exit_code}): #{detail.lines.last(3).join(" ")}")
      end

      def genuine_failure : Error?
        return nil if @stopped || !exited?
        failure
      end

      def close : Nil
        @output.try(&.close)
        @process.close
      rescue IO::Error
      end

      private def keep(chunk : Bytes) : Nil
        @tail.write(chunk)
        if @tail.size > TAIL_BYTES * 2
          text = @tail.to_s
          @tail = IO::Memory.new
          @tail.print(text[-TAIL_BYTES..])
        end
      end
    end
  end
end
