require "../spec_helper"
require "../../src/hotdish/realtime/pty"

private def read_until(io : IO, needle : String, timeout : Time::Span = 5.seconds) : String
  io.read_timeout = timeout
  output = IO::Memory.new
  buffer = Bytes.new(4096)
  deadline = Time.monotonic + timeout
  while Time.monotonic < deadline
    count = begin
      io.read(buffer)
    rescue IO::Error | IO::TimeoutError
      0
    end
    break if count == 0
    output.write(buffer[0, count])
    break if output.to_s.includes?(needle)
  end
  output.to_s
end

describe Hotdish::Realtime::Pty do
  it "runs a command and reports its exit code" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/echo", "hello"])
    read_until(pty.io, "hello").should contain("hello")
    pty.wait(5.seconds).should eq(0)
  end

  it "reports a failing exit code" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/sh", "-c", "exit 7"])
    pty.wait(5.seconds).should eq(7)
  end

  it "round trips through cat" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/cat"])
    pty.io.write("ping\n".to_slice)
    read_until(pty.io, "ping\r\nping").should contain("ping")
    pty.terminate
    pty.exited?.should be_true
  end

  it "passes environment variables" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/sh", "-c", "echo $HOTDISH_PTY_TEST"], {"HOTDISH_PTY_TEST" => "swordfish"})
    read_until(pty.io, "swordfish").should contain("swordfish")
    pty.wait(5.seconds)
  end

  it "starts with the requested size and resizes" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/cat"], cols: 100, rows: 30)
    pty.size.should eq({100, 30})
    pty.resize(132, 43)
    pty.size.should eq({132, 43})
    pty.terminate
  end

  it "shows the new size to the child" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/sh", "-c", "read line; stty size"])
    pty.resize(90, 33)
    pty.io.write("go\n".to_slice)
    read_until(pty.io, "33 90").should contain("33 90")
    pty.wait(5.seconds)
  end

  it "kills a child that ignores hangup" do
    pty = Hotdish::Realtime::Pty.spawn(["/bin/sh", "-c", "trap '' HUP; sleep 30"])
    sleep 100.milliseconds
    started = Time.monotonic
    pty.terminate(500.milliseconds)
    pty.exited?.should be_true
    (Time.monotonic - started).should be < 5.seconds
  end

  it "rejects arguments with null bytes" do
    expect_raises(Hotdish::Realtime::Pty::SpawnError) { Hotdish::Realtime::Pty.spawn(["/bin/echo", "a\0b"]) }
  end

  it "raises when the program does not exist" do
    expect_raises(Hotdish::Realtime::Pty::SpawnError) { Hotdish::Realtime::Pty.spawn(["/nonexistent/program"]) }
  end
end

private def open_fds : Int32
  Dir.children(File.exists?("/proc/self/fd") ? "/proc/self/fd" : "/dev/fd").size
end

describe "Hotdish::Realtime::Pty descriptors" do
  it "does not leak descriptors across spawn cycles" do
    run = -> do
      pty = Hotdish::Realtime::Pty.spawn(["/bin/echo", "x"])
      pty.io.read_timeout = 3.seconds
      buffer = Bytes.new(64)
      pty.io.read(buffer) rescue nil
      pty.terminate
      begin
        Hotdish::Realtime::Pty.spawn(["/nonexistent/program"])
      rescue Hotdish::Realtime::Pty::SpawnError
        nil
      end
    end
    run.call
    GC.collect
    before = open_fds
    30.times { run.call }
    GC.collect
    open_fds.should be <= before
  end
end
