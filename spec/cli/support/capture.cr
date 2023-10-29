require "../../spec_helper"

lib LibCapture
  fun dup(fd : Int32) : Int32
end

module CLISupport
  def self.capture(&) : {Int32, String}
    path = File.join(SpecSupport.tmpdir, "stdout")
    saved = IO::FileDescriptor.new(LibCapture.dup(1))
    code = 0
    File.open(path, "w") do |file|
      STDOUT.reopen(file)
      begin
        code = yield
      ensure
        STDOUT.flush
        STDOUT.reopen(saved)
        saved.close
      end
    end
    {code, File.read(path)}
  end
end
