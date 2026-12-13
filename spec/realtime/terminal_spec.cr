require "../spec_helper"
require "../../src/hotdish/realtime/terminal"
require "../../src/hotdish/realtime/vnc"
require "./support/stubs"

private def target(ip : String? = "100.64.0.9", username : String = "ubuntu") : Hotdish::Realtime::Target
  Hotdish::Realtime::Target.new("web01", RealtimeSpec::StubHost.new, ip, username, "5f0c2c0e-1111-4222-8333-944455556666")
end

private def audit_actions : Array(String)
  Hotdish.db.reader.query_all("SELECT action FROM audit_log ORDER BY id", as: String)
end

private def session_row(id : Int64) : {String, Int64?, String?}
  Hotdish.db.reader.query_one("SELECT mode, ended_at, recording_path FROM terminal_sessions WHERE id = ?", id) do |rs|
    {rs.read(String), rs.read(Int64?), rs.read(String?)}
  end
end

private def recording_of(id : Int64) : String
  session_row(id)[2] || raise "no recording"
end

private def build(sink, spawner, mode = Hotdish::Realtime::Terminal::Mode::Ssh, target = target, clock = RealtimeSpec::FakeClock.new, idle = 30.minutes, interval = 1.hour)
  Hotdish::Realtime::Terminal::Session.new(target, mode, sink, Hotdish::Audit::Actor.new("josh", "10.0.0.1"), 11_i64, spawner, 100, 30, idle, clock.clock, interval)
end

describe Hotdish::Realtime::Terminal do
  before_each do
    Hotdish::Paths.root = SpecSupport.tmpdir
  end

  describe ".ssh_argv" do
    it "builds the ssh command as an argument list" do
      argv = Hotdish::Realtime::Terminal.ssh_argv(target, "/keys/id", "/keys/known_hosts")
      argv.first.should eq("ssh")
      argv.should contain("-tt")
      argv[argv.index!("-F") + 1].should eq("/dev/null")
      argv.should contain("HostKeyAlias=hotdish-5f0c2c0e-1111-4222-8333-944455556666")
      argv[argv.index!("-i") + 1].should eq("/keys/id")
      argv.should contain("StrictHostKeyChecking=accept-new")
      argv.should contain("UserKnownHostsFile=/keys/known_hosts")
      argv.should contain("ConnectTimeout=8")
      argv.should contain("ServerAliveInterval=15")
      argv.last.should eq("ubuntu@100.64.0.9")
    end

    it "refuses a missing address" do
      expect_raises(Hotdish::Realtime::Error) { Hotdish::Realtime::Terminal.ssh_argv(target(nil), "/i", "/k") }
    end

    it "refuses usernames and addresses that could be read as options" do
      expect_raises(Hotdish::Realtime::Error) { Hotdish::Realtime::Terminal.ssh_argv(target(username: "-oProxyCommand=x"), "/i", "/k") }
      expect_raises(Hotdish::Realtime::Error) { Hotdish::Realtime::Terminal.ssh_argv(target("-oProxyCommand=x"), "/i", "/k") }
    end
  end

  describe ".close_for_session" do
    it "closes only sessions that belong to the logged out session" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner)
      session.start
      Hotdish::Realtime::Terminal.close_for_session(99_i64).should eq(0)
      sink.closed?.should be_false
      Hotdish::Realtime::Terminal.close_for_session(11_i64).should eq(1)
      sink.close_code.should eq(1001)
      session.closed?.should be_true
      sink.close_reason.should eq("signed out")
    end
  end

  describe Hotdish::Realtime::Terminal::Session do
    it "still tells the browser it closed when the end can't be saved" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner)
      session.start
      Hotdish.db.writer.exec("ALTER TABLE terminal_sessions RENAME TO terminal_sessions_gone")
      session.close("client closed")
      sink.close_code.should eq(1000)
    end

    it "relays output and input in ssh mode and records the session" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      session = build(sink, spawner)
      session.start
      backend.push("ubuntu@web01:~$ ")
      RealtimeSpec.eventually { sink.binary_text == "ubuntu@web01:~$ " }.should be_true
      session.input("ls\r".to_slice)
      String.new(backend.written.to_slice).should eq("ls\r")
      session.close("client closed")
      backend.closed?.should be_true
      sink.close_code.should eq(1000)

      mode, ended_at, recorded = session_row(session.id)
      path = recorded || raise "no recording"
      mode.should eq("ssh")
      ended_at.should_not be_nil
      File.exists?(path).should be_true
      cast = File.read_lines(path)
      JSON.parse(cast.first)["version"].as_i.should eq(2)
      JSON.parse(cast[1])[2].as_s.should eq("ubuntu@web01:~$ ")
      audit_actions.should eq(["terminal.open", "terminal.close"])
    end

    it "writes the mode and duration into the audit trail" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      clock = RealtimeSpec::FakeClock.new
      session = build(sink, spawner, clock: clock)
      session.start
      clock.advance(95.seconds)
      session.close("client closed")
      open_details, close_details = Hotdish.db.reader.query_all("SELECT details FROM audit_log ORDER BY id", as: String).map { |text| JSON.parse(text) }
      open_details["mode"].as_s.should eq("ssh")
      close_details["mode"].as_s.should eq("ssh")
      close_details["duration_seconds"].as_i.should eq(95)
      Hotdish.db.reader.query_one("SELECT actor FROM audit_log WHERE action = 'terminal.open'", as: String).should eq("josh")
    end

    it "does not record keystrokes" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner)
      session.start
      session.input("hunter2\r".to_slice)
      session.close("client closed")
      path = recording_of(session.id)
      File.read(path).should_not contain("hunter2")
    end

    it "falls back to serial when ssh fails fast with a connection error" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      ssh = RealtimeSpec::FakeBackend.new(255, true)
      serial = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = ssh
      spawner.serial_backend = serial
      session = build(sink, spawner)
      session.start
      ssh.push("ssh: connect to host 100.64.0.9 port 22: Connection refused\r\n")
      ssh.finish
      RealtimeSpec.eventually { spawner.serial_calls == 1 }.should be_true
      message = sink.json("mode").first
      message["mode"].as_s.should eq("serial")
      message["reason"].as_s.should contain("Connection refused")
      session.mode.serial?.should be_true
      serial.push("web01 login: ")
      RealtimeSpec.eventually { sink.binary_text.ends_with?("web01 login: ") }.should be_true
      session.input("root".to_slice)
      String.new(serial.written.to_slice).should eq("root")
      session.closed?.should be_false
      session.close("client closed")
      session_row(session.id)[0].should eq("serial")
    end

    it "goes straight to serial when the vm has no tailscale address" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.serial_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner, target: target(nil))
      session.start
      spawner.ssh_calls.should eq(0)
      spawner.serial_calls.should eq(1)
      sink.json("mode").first["reason"].as_s.should eq("this VM has no Tailscale address")
      session.close("client closed")
    end

    it "falls back to serial when ssh cannot be started" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_error = Hotdish::Realtime::Pty::SpawnError.new("could not execute ssh")
      spawner.serial_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner)
      session.start
      spawner.serial_calls.should eq(1)
      sink.json("mode").first["reason"].as_s.should contain("could not execute ssh")
      session.close("client closed")
    end

    it "closes normally when the shell exits cleanly" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      ssh = RealtimeSpec::FakeBackend.new(0, true)
      spawner.ssh_backend = ssh
      session = build(sink, spawner)
      session.start
      ssh.push("logout\r\n")
      ssh.finish
      RealtimeSpec.eventually { sink.closed? }.should be_true
      spawner.serial_calls.should eq(0)
      sink.close_code.should eq(1000)
      audit_actions.should eq(["terminal.open", "terminal.close"])
    end

    it "does not fall back after a real session that ended with an error code" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      ssh = RealtimeSpec::FakeBackend.new(2, true)
      spawner.ssh_backend = ssh
      session = build(sink, spawner)
      session.start
      ssh.push("ubuntu@web01:~$ false\r\n")
      ssh.finish
      RealtimeSpec.eventually { sink.closed? }.should be_true
      spawner.serial_calls.should eq(0)
    end

    it "reports an unavailable serial console and closes" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.serial_error = Hotdish::Host::Error.new("virsh is gone")
      session = build(sink, spawner, Hotdish::Realtime::Terminal::Mode::Serial)
      session.start
      sink.close_reason.to_s.should contain("virsh is gone")
      sink.close_code.should eq(1011)
      session.closed?.should be_true
    end

    it "applies resize messages to the backend and the recording" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      session = build(sink, spawner)
      session.start
      session.control(%({"type":"resize","cols":132,"rows":43}))
      session.control(%({"type":"resize","cols":5000,"rows":0}))
      session.control("garbage")
      session.control(%({"type":"other"}))
      backend.sizes.should eq([{132, 43}, {1000, 1}])
      session.close("client closed")
      path = recording_of(session.id)
      File.read(path).should contain(%(,"r","132x43"]))
    end

    it "closes after the idle limit and not before" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      clock = RealtimeSpec::FakeClock.new
      session = build(sink, spawner, clock: clock, idle: 30.minutes)
      session.start
      clock.advance(29.minutes)
      session.check_idle.should be_false
      session.input("a".to_slice)
      clock.advance(29.minutes)
      session.check_idle.should be_false
      clock.advance(2.minutes)
      session.check_idle.should be_true
      sink.close_reason.should eq("idle too long")
      session.closed?.should be_true
    end

    it "disconnects idle sessions from its own watchdog" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      clock = RealtimeSpec::FakeClock.new
      session = build(sink, spawner, clock: clock, idle: 1.minute, interval: 10.milliseconds)
      session.start
      clock.advance(2.minutes)
      RealtimeSpec.eventually { sink.closed? }.should be_true
    end

    it "shuts down with signed out when the web session is gone" do
      alive = true
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      session = Hotdish::Realtime::Terminal::Session.new(target, Hotdish::Realtime::Terminal::Mode::Ssh, sink, Hotdish::Audit::Actor.new("josh"), 11_i64, spawner, 80, 24, 30.minutes, alive: -> { alive })
      session.start
      session.tick
      session.closed?.should be_false
      alive = false
      session.tick
      session.closed?.should be_true
      sink.close_reason.should eq("signed out")
      backend.closed?.should be_true
      audit_actions.should eq(["terminal.open", "terminal.close"])
    end

    it "polls the session check from its own watchdog" do
      alive = true
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      session = Hotdish::Realtime::Terminal::Session.new(target, Hotdish::Realtime::Terminal::Mode::Ssh, sink, Hotdish::Audit::Actor.new("josh"), 11_i64, spawner, 80, 24, 30.minutes, check_interval: 10.milliseconds, alive: -> { alive })
      session.start
      alive = false
      RealtimeSpec.eventually { sink.closed? }.should be_true
    end

    it "closes an idle session even when the client socket is hung" do
      sink = RealtimeSpec::HungSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      clock = RealtimeSpec::FakeClock.new
      session = build(sink, spawner, clock: clock, idle: 1.minute)
      session.start
      backend.push("output the client never reads")
      sleep 20.milliseconds
      clock.advance(2.minutes)
      finished = Channel(Bool).new
      spawn { finished.send(session.check_idle) }
      select
      when result = finished.receive
        result.should be_true
      when timeout(2.seconds)
        fail "check_idle blocked on a hung sink"
      end
      backend.closed?.should be_true
      sink.close_reason.should eq("idle too long")
      sink.release
    end

    it "shuts down a hung session for logout" do
      sink = RealtimeSpec::HungSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      session = build(sink, spawner)
      session.start
      backend.push("stuck")
      sleep 20.milliseconds
      finished = Channel(Nil).new
      spawn do
        Hotdish::Realtime::Terminal.close_for_session(11_i64)
        finished.send(nil)
      end
      select
      when finished.receive
      when timeout(2.seconds)
        fail "shutdown blocked on a hung sink"
      end
      backend.closed?.should be_true
      sink.release
    end

    it "stops recording at the size cap but keeps the session" do
      Hotdish::Settings.set("terminal.recording_max_mb", "1")
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      backend = RealtimeSpec::FakeBackend.new
      spawner.ssh_backend = backend
      session = build(sink, spawner)
      session.start
      chunk = "x" * 4000
      400.times { backend.push(chunk) }
      RealtimeSpec.eventually { sink.binaries.sum(&.size) >= 400 * 4000 }.should be_true
      session.closed?.should be_false
      session.input("still works".to_slice)
      String.new(backend.written.to_slice).should eq("still works")
      session.close("client closed")
      path = recording_of(session.id)
      File.size(path).should be <= 1024 * 1024
      last = JSON.parse(File.read_lines(path).last)
      last[1].as_s.should eq("m")
    end

    it "serial mode skips ssh entirely" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.serial_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner, Hotdish::Realtime::Terminal::Mode::Serial)
      session.start
      spawner.ssh_calls.should eq(0)
      sink.json("mode").should be_empty
      session_row(session.id)[0].should eq("serial")
      session.close("client closed")
    end

    it "closes when the client closes twice without double auditing" do
      sink = RealtimeSpec::FakeSink.new
      spawner = RealtimeSpec::FakeSpawner.new
      spawner.ssh_backend = RealtimeSpec::FakeBackend.new
      session = build(sink, spawner)
      session.start
      session.close("client closed")
      session.close("client closed")
      audit_actions.count("terminal.close").should eq(1)
    end
  end
end

private class Duplex < IO
  getter written = IO::Memory.new
  getter? shut = false

  def initialize
    @queue = Channel(Bytes?).new(16)
    @pending = Bytes.empty
  end

  def push(text : String) : Nil
    @queue.send(text.to_slice.dup)
  end

  def read(slice : Bytes) : Int32
    if @pending.empty?
      chunk = @queue.receive?
      return 0 unless chunk
      @pending = chunk
    end
    count = Math.min(slice.size, @pending.size)
    @pending[0, count].copy_to(slice)
    @pending = @pending[count, @pending.size - count]
    count
  end

  def write(slice : Bytes) : Nil
    @written.write(slice)
  end

  def close : Nil
    return if @shut
    @shut = true
    @queue.close
  end

  def closed? : Bool
    @shut
  end
end

describe Hotdish::Realtime::Vnc::Session do
  before_each do
    Hotdish::Paths.root = SpecSupport.tmpdir
  end

  it "proxies bytes both ways and audits the session" do
    sink = RealtimeSpec::FakeSink.new
    upstream = Duplex.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { upstream.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64)
    session.start
    upstream.push("RFB 003.008\n")
    RealtimeSpec.eventually { sink.binary_text == "RFB 003.008\n" }.should be_true
    session.input("RFB 003.008\n".to_slice)
    String.new(upstream.written.to_slice).should eq("RFB 003.008\n")
    session.close("client closed")
    upstream.shut?.should be_true
    audit_actions.should eq(["vnc.open", "vnc.close"])
    Hotdish.db.reader.query_one("SELECT mode FROM terminal_sessions WHERE id = ?", session.id, as: String).should eq("vnc")
    Hotdish.db.reader.query_one("SELECT recording_path FROM terminal_sessions WHERE id = ?", session.id, as: String?).should be_nil
  end

  it "closes the browser socket when the vnc server hangs up" do
    sink = RealtimeSpec::FakeSink.new
    upstream = Duplex.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { upstream.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64)
    session.start
    upstream.close
    RealtimeSpec.eventually { sink.closed? }.should be_true
    audit_actions.should eq(["vnc.open", "vnc.close"])
  end

  it "closes on idle and on logout" do
    clock = RealtimeSpec::FakeClock.new
    sink = RealtimeSpec::FakeSink.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { Duplex.new.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64, 10.minutes, clock.clock, 1.hour)
    session.start
    clock.advance(11.minutes)
    session.check_idle.should be_true
    sink.close_reason.should eq("idle too long")

    other_sink = RealtimeSpec::FakeSink.new
    other = Hotdish::Realtime::Vnc::Session.new("web01", -> { Duplex.new.as(IO) }, other_sink, Hotdish::Audit::Actor.new("josh"), 6_i64)
    other.start
    Hotdish::Realtime::Terminal.close_for_session(6_i64).should eq(1)
    other_sink.close_code.should eq(1001)
  end

  it "does not treat protocol traffic as activity for the idle timer" do
    clock = RealtimeSpec::FakeClock.new
    sink = RealtimeSpec::FakeSink.new
    upstream = Duplex.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { upstream.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64, 10.minutes, clock.clock, 1.hour)
    session.start
    session.input("RFB 003.008\n".to_slice)
    session.input(Bytes[1_u8])
    session.input(Bytes[1_u8])
    request = Bytes[3_u8, 1_u8, 0_u8, 0_u8, 0_u8, 0_u8, 3_u8, 0_u8, 2_u8, 0_u8]
    9.times do
      clock.advance(1.minute)
      session.input(request)
    end
    clock.advance(2.minutes)
    session.check_idle.should be_true
    sink.close_reason.should eq("idle too long")
  end

  it "keeps the session alive while the user types" do
    clock = RealtimeSpec::FakeClock.new
    sink = RealtimeSpec::FakeSink.new
    upstream = Duplex.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { upstream.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64, 10.minutes, clock.clock, 1.hour)
    session.start
    session.input("RFB 003.008\n".to_slice)
    session.input(Bytes[1_u8])
    session.input(Bytes[1_u8])
    clock.advance(9.minutes)
    session.input(Bytes[5_u8, 0_u8, 0_u8, 1_u8, 0_u8, 1_u8])
    clock.advance(9.minutes)
    session.check_idle.should be_false
  end

  it "shuts down when the web session is gone" do
    alive = true
    sink = RealtimeSpec::FakeSink.new
    upstream = Duplex.new
    session = Hotdish::Realtime::Vnc::Session.new("web01", -> { upstream.as(IO) }, sink, Hotdish::Audit::Actor.new("josh"), 5_i64, alive: -> { alive })
    session.start
    session.tick
    session.closed?.should be_false
    alive = false
    session.tick
    session.closed?.should be_true
    sink.close_reason.should eq("signed out")
    upstream.shut?.should be_true
  end

  it "does not open anything when the host refuses" do
    sink = RealtimeSpec::FakeSink.new
    opener = -> : IO { raise Hotdish::Host::Error.new("vnc is off") }
    session = Hotdish::Realtime::Vnc::Session.new("web01", opener, sink, Hotdish::Audit::Actor.new("josh"), 5_i64)
    session.start
    sink.close_code.should eq(1011)
    sink.close_reason.to_s.should contain("vnc is off")
    session.closed?.should be_true
    audit_actions.should be_empty
  end
end
