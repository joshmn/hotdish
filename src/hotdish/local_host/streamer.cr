require "../host"
require "../jobs/reporter"

module Hotdish
  class LocalHost < Host
    module Streamer
      def self.run(command : String, args : Array(String), reporter : Jobs::Reporter, redact : Enumerable(String) = [] of String, env : Hash(String, String)? = nil) : Int32
        process = Process.new(command, args, env: env, input: Process::Redirect::Close, output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
        lines = Channel(String?).new(64)
        {process.output, process.error}.each do |io|
          spawn do
            io.each_line { |line| lines.send(line) }
          rescue IO::Error
          ensure
            lines.send(nil)
          end
        end
        finished = 0
        while finished < 2
          line = lines.receive
          if line
            reporter.log(Shell.redact(line.rstrip, redact))
            reporter.check_cancelled! if reporter.cancelled?
          else
            finished += 1
          end
        end
        process.wait.exit_code
      rescue error : Jobs::Cancelled
        process.try { |running| running.terminate rescue nil }
        raise error
      rescue error : File::NotFoundError | IO::Error
        raise Host::Error.new("couldn't run #{command}: #{error.message}")
      end
    end
  end
end
