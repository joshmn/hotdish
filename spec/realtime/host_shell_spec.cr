require "../spec_helper"
require "../../src/hotdish/realtime/host_shell"
require "./support/stubs"

class ShellSpecHost < RealtimeSpec::StubHost
  property backend : Hotdish::Realtime::Backend? = nil
  property error : Exception? = nil
  getter opened = [] of {Int32, Int32}

  def open_root_shell(cols : Int32, rows : Int32) : Hotdish::Realtime::Backend
    @opened << {cols, rows}
    if failure = @error
      raise failure
    end
    @backend || raise Hotdish::Host::Error.new("no backend")
  end
end

private def shell_host : ShellSpecHost
  ShellSpecHost.new(7_i64, "pv-dallas")
end

private def build_shell(host, sink, clock = RealtimeSpec::FakeClock.new, idle = 30.minutes, interval = 1.hour, alive = -> { true })
  Hotdish::Realtime::HostShell::Session.new(host, sink, Hotdish::Audit::Actor.new("josh", "10.0.0.1"), 21_i64, Hotdish::Realtime::HostShell::DefaultOpener.new, 120, 40, idle, clock.clock, interval, alive)
end

private def audit_rows : Array({String, String?, JSON::Any})
  Hotdish.db.reader.query_all("SELECT action, target, details FROM audit_log ORDER BY id", as: {String, String?, String}).map { |row| {row[0], row[1], JSON.parse(row[2])} }
end

private def user(token : Bool = false, totp : Bool = true, session : Int64? = 21_i64) : Hotdish::Web::CurrentUser
  Hotdish::Web::CurrentUser.new(1_i64, "josh", session, "csrf", totp, token ? "cli" : nil)
end

describe Hotdish::Realtime::HostShell do
  before_each do
    Hotdish::Paths.root = SpecSupport.tmpdir
    Hotdish::Realtime::HostShell::Tickets.reset!
  end

  describe ".supported?" do
    it "offers a terminal only on hosts that can open a root shell" do
      Hotdish::Realtime::HostShell.supported?(shell_host).should be_true
      Hotdish::Realtime::HostShell.supported?(RealtimeSpec::StubHost.new).should be_false
      Hotdish::Realtime::HostShell.supported?(nil).should be_false
    end

    it "refuses to open a shell on a host without one" do
      expect_raises(Hotdish::Realtime::Error, /can't open a host terminal/) do
        Hotdish::Realtime::HostShell.open(RealtimeSpec::StubHost.new, 80, 24)
      end
    end
  end

  describe ".access" do
    it "lets only signed in browser sessions that passed two factor through" do
      Hotdish::Realtime::HostShell.access(user, true).should be_nil
      Hotdish::Realtime::HostShell.access(nil, true).should eq("not signed in")
      Hotdish::Realtime::HostShell.access(user(token: true, session: nil), true).should eq("tokens can't open a host terminal")
      Hotdish::Realtime::HostShell.access(user(totp: false), true).should eq("two-factor verification required")
      Hotdish::Realtime::HostShell.access(user(session: nil), true).should_not be_nil
      Hotdish::Realtime::HostShell.access(user, false).should eq("origin doesn't match the panel")
    end
  end

  describe Hotdish::Realtime::HostShell::Tickets do
    it "hands out single use tickets tied to one browser session and one host" do
      ticket = Hotdish::Realtime::HostShell::Tickets.issue(21_i64, 7_i64)
      Hotdish::Realtime::HostShell::Tickets.claim(ticket, 21_i64, 7_i64).should be_true
      Hotdish::Realtime::HostShell::Tickets.claim(ticket, 21_i64, 7_i64).should be_false
    end

    it "refuses a ticket from another session, for another host, or with no session" do
      ticket = Hotdish::Realtime::HostShell::Tickets.issue(21_i64, 7_i64)
      Hotdish::Realtime::HostShell::Tickets.claim(ticket, 22_i64, 7_i64).should be_false
      other = Hotdish::Realtime::HostShell::Tickets.issue(21_i64, 7_i64)
      Hotdish::Realtime::HostShell::Tickets.claim(other, 21_i64, 8_i64).should be_false
      third = Hotdish::Realtime::HostShell::Tickets.issue(21_i64, 7_i64)
      Hotdish::Realtime::HostShell::Tickets.claim(third, nil, 7_i64).should be_false
      Hotdish::Realtime::HostShell::Tickets.claim("", 21_i64, 7_i64).should be_false
    end

    it "expires tickets that sat around too long" do
      clock = RealtimeSpec::FakeClock.new
      ticket = Hotdish::Realtime::HostShell::Tickets.issue(21_i64, 7_i64, clock.clock)
      clock.advance(Hotdish::Realtime::HostShell::Tickets::TTL + 1.second)
      Hotdish::Realtime::HostShell::Tickets.claim(ticket, 21_i64, 7_i64, clock.clock).should be_false
    end
  end

  describe Hotdish::Realtime::HostShell::Session do
    it "relays the shell, records it against the host and audits open and close" do
      host = shell_host
      backend = RealtimeSpec::FakeBackend.new
      host.backend = backend
      sink = RealtimeSpec::FakeSink.new
      clock = RealtimeSpec::FakeClock.new
      session = build_shell(host, sink, clock)
      session.start
      host.opened.should eq([{120, 40}])
      backend.push("root@pv-dallas:~# ")
      RealtimeSpec.eventually { sink.binary_text == "root@pv-dallas:~# " }.should be_true
      session.input("uptime\r".to_slice)
      String.new(backend.written.to_slice).should eq("uptime\r")
      clock.advance(42.seconds)
      session.close("client closed")
      backend.closed?.should be_true
      sink.close_code.should eq(1000)

      row = Hotdish::Realtime::Recordings.find!(session.id)
      row.mode.should eq("host")
      row.host?.should be_true
      row.host_id.should eq(7_i64)
      row.vm_name.should eq("pv-dallas")
      row.actor.should eq("josh")
      row.ended_at.should_not be_nil
      path = row.recording_path || raise "no recording"
      lines = File.read_lines(path)
      header = JSON.parse(lines.first)
      header["width"].as_i.should eq(120)
      header["height"].as_i.should eq(40)
      header["title"].as_s.should eq("pv-dallas root shell")
      JSON.parse(lines[1])[2].as_s.should eq("root@pv-dallas:~# ")
      File.read(path).should_not contain("uptime")

      rows = audit_rows
      rows.map(&.[0]).should eq(["host.terminal.open", "host.terminal.close"])
      rows.map(&.[1]).should eq(["host:pv-dallas", "host:pv-dallas"])
      rows[0][2]["session"].as_s.should eq(session.id.to_s)
      rows[0][2]["host_id"].as_i.should eq(7)
      rows[1][2]["duration_seconds"].as_i.should eq(42)
      rows[1][2]["reason"].as_s.should eq("client closed")
      Hotdish::Realtime::Recordings.for_host(7_i64).map(&.id).should eq([session.id])
      Hotdish::Realtime::Recordings.for_vm("pv-dallas").should be_empty
    end

    it "passes resizes to the shell and the recording" do
      host = shell_host
      backend = RealtimeSpec::FakeBackend.new
      host.backend = backend
      session = build_shell(host, RealtimeSpec::FakeSink.new)
      session.start
      session.control(%({"type":"resize","cols":200,"rows":50}))
      session.control(%({"type":"resize","cols":0,"rows":9000}))
      session.control("nonsense")
      backend.sizes.should eq([{200, 50}, {1, 1000}])
      session.close("client closed")
      File.read(Hotdish::Realtime::Recordings.find!(session.id).recording_path.not_nil!).should contain(%(,"r","200x50"]))
    end

    it "closes after the idle limit from its own watchdog" do
      host = shell_host
      host.backend = RealtimeSpec::FakeBackend.new
      sink = RealtimeSpec::FakeSink.new
      clock = RealtimeSpec::FakeClock.new
      session = build_shell(host, sink, clock, idle: 1.minute, interval: 10.milliseconds)
      session.start
      clock.advance(59.seconds)
      sleep 50.milliseconds
      session.closed?.should be_false
      clock.advance(2.seconds)
      RealtimeSpec.eventually { session.closed? }.should be_true
      sink.close_reason.should eq("idle too long")
      audit_rows.last[2]["reason"].as_s.should eq("idle too long")
    end

    it "keeps an active session open past the idle limit" do
      host = shell_host
      host.backend = RealtimeSpec::FakeBackend.new
      clock = RealtimeSpec::FakeClock.new
      session = build_shell(host, RealtimeSpec::FakeSink.new, clock, idle: 1.minute)
      session.start
      clock.advance(50.seconds)
      session.input("ls\r".to_slice)
      clock.advance(50.seconds)
      session.check_idle.should be_false
      session.close("client closed")
    end

    it "closes when the browser session signs out" do
      host = shell_host
      host.backend = RealtimeSpec::FakeBackend.new
      sink = RealtimeSpec::FakeSink.new
      session = build_shell(host, sink)
      session.start
      Hotdish::Realtime::Connections.close_for_session(21_i64).should eq(1)
      session.closed?.should be_true
      sink.close_code.should eq(1001)
      sink.close_reason.should eq("signed out")
    end

    it "shows the host's own message when the shell can't open, and still audits it" do
      host = shell_host
      host.error = Hotdish::Host::Error.new("update pv-dallas's agent to use this")
      sink = RealtimeSpec::FakeSink.new
      session = build_shell(host, sink)
      session.start
      session.closed?.should be_true
      sink.close_code.should eq(1011)
      sink.close_reason.should eq("update pv-dallas's agent to use this")
      audit_rows.map(&.[0]).should eq(["host.terminal.open", "host.terminal.close"])
      Hotdish::Realtime::Recordings.find!(session.id).ended_at.should_not be_nil
    end

    it "says how the shell ended" do
      host = shell_host
      backend = RealtimeSpec::FakeBackend.new(1)
      host.backend = backend
      sink = RealtimeSpec::FakeSink.new
      session = build_shell(host, sink)
      session.start
      backend.push("sudo: a password is required\r\n")
      backend.finish
      RealtimeSpec.eventually { session.closed? }.should be_true
      sink.close_reason.should eq("the shell exited with code 1")

      clean = shell_host
      done = RealtimeSpec::FakeBackend.new(0)
      clean.backend = done
      other = RealtimeSpec::FakeSink.new
      ended = build_shell(clean, other)
      ended.start
      done.finish
      RealtimeSpec.eventually { ended.closed? }.should be_true
      other.close_reason.should eq("session ended")
    end
  end
end

describe Hotdish::Realtime::RootShell do
  it "runs the helper through sudo without a password prompt" do
    Hotdish::Realtime::RootShell.argv.should eq(["sudo", "-n", Hotdish::Paths.helper, "host-shell"])
    Hotdish::Realtime::RootShell.argv([] of String).should eq([Hotdish::Paths.helper, "host-shell"])
  end

  it "reads only well formed resize messages" do
    Hotdish::Realtime::RootShell.parse_resize(Hotdish::Realtime::RootShell.resize_message(90, 33)).should eq({90, 33})
    Hotdish::Realtime::RootShell.parse_resize(%({"type":"resize","cols":-4,"rows":4000})).should eq({1, 1000})
    Hotdish::Realtime::RootShell.parse_resize(%({"type":"resize","cols":"80"})).should be_nil
    Hotdish::Realtime::RootShell.parse_resize(%({"type":"ping"})).should be_nil
    Hotdish::Realtime::RootShell.parse_resize("[1,2]").should be_nil
    Hotdish::Realtime::RootShell.parse_resize("not json").should be_nil
  end

  it "starts the shell in a pty with xterm-256color and the requested size" do
    pty = Hotdish::Realtime::RootShell.spawn(101, 33, ["/bin/sh", "-c", "echo \"term=$TERM size=$(stty size)\""])
    output = IO::Memory.new
    buffer = Bytes.new(1024)
    begin
      while (count = pty.io.read(buffer)) > 0
        output.write(buffer[0, count])
      end
    rescue IO::Error
    end
    pty.wait(5.seconds).should eq(0)
    output.to_s.should contain("term=xterm-256color size=33 101")
  end
end

describe "terminal sessions migration" do
  it "accepts host sessions and keeps vm sessions working" do
    host_row = Hotdish::Realtime::Recordings.begin_session("pv-dallas", "josh", "host", false, 7_i64)
    vm_row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", false)
    host_row.host_id.should eq(7_i64)
    vm_row.host_id.should be_nil
    vm_row.host?.should be_false
    expect_raises(Exception) do
      Hotdish.db.writer.exec("INSERT INTO terminal_sessions (vm_name, actor, mode) VALUES ('x', 'y', 'telnet')")
    end
  end
end
