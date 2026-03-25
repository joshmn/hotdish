require "./support/helpers"

private def check_for(vm_id : Int64, kind : String, target : String, expected : Int32? = nil) : Hotdish::Monitoring::Check
  Hotdish::Monitoring::Checks.create(vm_id, kind, target, expected, 60, MonitoringSpec.actor)
end

private def responder(statuses : Hash(String, Int32)) : Proc(HTTP::Server::Context, Nil)
  ->(context : HTTP::Server::Context) do
    path = context.request.path
    if path == "/slow"
      sleep 3.seconds
    end
    status = statuses.fetch(path, 200)
    context.response.status_code = status
    context.response.headers["Location"] = "/elsewhere" if status.in?(301, 302)
    context.response.print "body"
    nil
  end
end

describe Hotdish::Monitoring::Checks do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new
  vm_id = 0_i64

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
    vm_id = MonitoringSpec.insert_vm("web01")
    Hotdish::Monitoring::Checks.http_timeout = 10.seconds
    Hotdish::Monitoring::Checks.tcp_timeout = 5.seconds
  end

  describe "http" do
    it "passes on the expected status" do
      MonitoringSpec.with_server(responder({"/ok" => 200, "/teapot" => 418})) do |port|
        Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/ok")).ok.should be_true
        Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/teapot", 418)).ok.should be_true
      end
    end

    it "fails on an unexpected status with a readable error" do
      MonitoringSpec.with_server(responder({"/bad" => 503})) do |port|
        result = Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/bad"))
        result.ok.should be_false
        result.error.should eq "got HTTP 503, expected 200"
      end
    end

    it "does not follow redirects" do
      MonitoringSpec.with_server(responder({"/moved" => 301})) do |port|
        Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/moved")).error.should eq "got HTTP 301, expected 200"
        Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/moved", 301)).ok.should be_true
      end
    end

    it "fails when nothing is listening" do
      result = Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:1/"))
      result.ok.should be_false
      result.error.should_not be_nil
    end

    it "times out slow servers" do
      Hotdish::Monitoring::Checks.http_timeout = 300.milliseconds
      MonitoringSpec.with_server(responder({} of String => Int32)) do |port|
        started = Time.instant
        result = Hotdish::Monitoring::Checks.probe(check_for(vm_id, "http", "http://127.0.0.1:#{port}/slow"))
        result.ok.should be_false
        (Time.instant - started).should be < 2.seconds
      end
    end
  end

  describe "tcp" do
    it "connects to an open port" do
      server = TCPServer.new("127.0.0.1", 0)
      spawn { while client = server.accept?
        client.close
      end }
      Hotdish::Monitoring::Checks.probe(check_for(vm_id, "tcp", "127.0.0.1:#{server.local_address.port}")).ok.should be_true
      server.close
    end

    it "fails on a closed port" do
      result = Hotdish::Monitoring::Checks.probe(check_for(vm_id, "tcp", "127.0.0.1:1"))
      result.ok.should be_false
      result.error.should_not be_nil
    end

    it "parses host and port targets" do
      Hotdish::Monitoring::Checks.split_host_port("10.0.0.5:22").should eq({"10.0.0.5", 22})
      Hotdish::Monitoring::Checks.split_host_port("[::1]:8080").should eq({"::1", 8080})
      Hotdish::Monitoring::Checks.split_host_port("noport").should eq({nil, nil})
      Hotdish::Monitoring::Checks.split_host_port("host:99999").should eq({nil, nil})
    end
  end

  describe "results" do
    it "records success and failure counters" do
      MonitoringSpec.with_server(responder({"/bad" => 500})) do |port|
        good = check_for(vm_id, "http", "http://127.0.0.1:#{port}/ok")
        bad = check_for(vm_id, "http", "http://127.0.0.1:#{port}/bad")
        Hotdish::Monitoring::Checks.run_check(good, clock.now).ok.should be_true
        Hotdish::Monitoring::Checks.run_check(bad, clock.now)
        Hotdish::Monitoring::Checks.run_check(bad, clock.now + 60)
        saved_good = Hotdish::Monitoring::Checks.find(good.id).not_nil!
        saved_good.last_ok.should eq clock.now
        saved_good.last_error.should be_nil
        saved_good.consecutive_failures.should eq 0
        saved_good.state.should eq "ok"
        saved_bad = Hotdish::Monitoring::Checks.find(bad.id).not_nil!
        saved_bad.last_ok.should be_nil
        saved_bad.last_error.should eq "got HTTP 500, expected 200"
        saved_bad.consecutive_failures.should eq 2
        saved_bad.last_checked_at.should eq clock.now + 60
        saved_bad.state.should eq "failing"
        Hotdish.db.writer.exec("UPDATE checks SET target = ? WHERE id = ?", "http://127.0.0.1:#{port}/ok", bad.id)
        Hotdish::Monitoring::Checks.run_check(Hotdish::Monitoring::Checks.find(bad.id).not_nil!, clock.now + 120)
        Hotdish::Monitoring::Checks.find(bad.id).not_nil!.consecutive_failures.should eq 0
      end
    end

    it "selects checks that are due by interval" do
      first = check_for(vm_id, "tcp", "127.0.0.1:1")
      second = check_for(vm_id, "tcp", "127.0.0.1:2")
      disabled = check_for(vm_id, "tcp", "127.0.0.1:3")
      Hotdish::Monitoring::Checks.set_enabled(disabled.id, false, MonitoringSpec.actor)
      Hotdish::Monitoring::Checks.due(clock.now).map(&.id).sort.should eq [first.id, second.id]
      Hotdish.db.writer.exec("UPDATE checks SET last_checked_at = ? WHERE id = ?", clock.now - 59, first.id)
      Hotdish.db.writer.exec("UPDATE checks SET last_checked_at = ? WHERE id = ?", clock.now - 60, second.id)
      Hotdish::Monitoring::Checks.due(clock.now).map(&.id).should eq [second.id]
    end

    it "probes without a stored check for the remote agent" do
      MonitoringSpec.with_server(responder({"/bad" => 503})) do |port|
        Hotdish::Monitoring::Checks.probe("http", "http://127.0.0.1:#{port}/ok", nil).ok.should be_true
        Hotdish::Monitoring::Checks.probe("http", "http://127.0.0.1:#{port}/bad", 503).ok.should be_true
        Hotdish::Monitoring::Checks.probe("http", "http://127.0.0.1:#{port}/bad", nil).error.should eq "got HTTP 503, expected 200"
      end
    end

    it "leaves checks on remote hosts to the agent" do
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'rack2', 'remote', 'online')")
      remote_vm = MonitoringSpec.insert_vm("far01", 2_i64)
      near = check_for(vm_id, "tcp", "127.0.0.1:1")
      check_for(remote_vm, "tcp", "127.0.0.1:1")
      Hotdish::Monitoring::Checks.due(clock.now).map(&.id).should eq [near.id]
    end

    it "runs due checks in the background" do
      server = TCPServer.new("127.0.0.1", 0)
      spawn { while client = server.accept?
        client.close
      end }
      check = check_for(vm_id, "tcp", "127.0.0.1:#{server.local_address.port}")
      Hotdish::Monitoring::Checks.run_due(clock.now).should eq 1
      20.times do
        break if Hotdish::Monitoring::Checks.find(check.id).not_nil!.last_checked_at
        sleep 50.milliseconds
      end
      Hotdish::Monitoring::Checks.find(check.id).not_nil!.last_checked_at.should_not be_nil
      server.close
    end
  end

  describe "crud" do
    it "creates, updates, toggles and deletes with audit entries" do
      actor = MonitoringSpec.actor
      check = Hotdish::Monitoring::Checks.create(vm_id, "http", "https://example.com/health", nil, 30, actor)
      check.expected_status.should eq 200
      check.vm_name.should eq "web01"
      updated = Hotdish::Monitoring::Checks.update(check.id, vm_id, "tcp", "10.0.0.5:443", nil, 120, actor)
      updated.kind.should eq "tcp"
      updated.expected_status.should be_nil
      updated.interval_seconds.should eq 120
      Hotdish::Monitoring::Checks.set_enabled(check.id, false, actor).should be_true
      Hotdish::Monitoring::Checks.find(check.id).not_nil!.enabled.should be_false
      Hotdish::Monitoring::Checks.delete(check.id, actor).should be_true
      Hotdish::Monitoring::Checks.delete(check.id, actor).should be_false
      Hotdish.db.reader.query_all("SELECT action FROM audit_log ORDER BY id", as: String).should eq ["check.create", "check.update", "check.disable", "check.delete"]
    end

    it "validates input" do
      actor = MonitoringSpec.actor
      expect_raises(Hotdish::Monitoring::ValidationError, "pick a VM") { Hotdish::Monitoring::Checks.create(9999_i64, "tcp", "10.0.0.5:22", nil, 60, actor) }
      expect_raises(Hotdish::Monitoring::ValidationError, "http or tcp") { Hotdish::Monitoring::Checks.create(vm_id, "icmp", "10.0.0.5", nil, 60, actor) }
      expect_raises(Hotdish::Monitoring::ValidationError, "interval") { Hotdish::Monitoring::Checks.create(vm_id, "tcp", "10.0.0.5:22", nil, 5, actor) }
      expect_raises(Hotdish::Monitoring::ValidationError, "URL") { Hotdish::Monitoring::Checks.create(vm_id, "http", "10.0.0.5", nil, 60, actor) }
      expect_raises(Hotdish::Monitoring::ValidationError, "host:port") { Hotdish::Monitoring::Checks.create(vm_id, "tcp", "10.0.0.5", nil, 60, actor) }
      expect_raises(Hotdish::Monitoring::ValidationError, "expected status") { Hotdish::Monitoring::Checks.create(vm_id, "http", "http://x.example.com", 42, 60, actor) }
    end

    it "removes checks with their vm" do
      check_for(vm_id, "tcp", "10.0.0.5:22")
      Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
      Hotdish::Monitoring::Checks.all.should be_empty
    end
  end
end

describe Hotdish::Monitoring::DeadMan do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  it "does nothing without a url" do
    Hotdish::Monitoring::DeadMan.configured?.should be_false
    Hotdish::Monitoring::DeadMan.ping.should be_false
    Hotdish::Monitoring::DeadMan.tick(clock.now).should be_false
  end

  it "pings the configured url with a get" do
    methods = [] of String
    handler = ->(context : HTTP::Server::Context) do
      methods << "#{context.request.method} #{context.request.resource}"
      context.response.print "ok"
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/ping/abc")
      Hotdish::Monitoring::DeadMan.ping.should be_true
    end
    methods.should eq ["GET /ping/abc"]
  end

  it "pings with no hosts at all, since the panel itself is up" do
    count = 0
    handler = ->(context : HTTP::Server::Context) do
      count += 1
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish.db.writer.exec("DELETE FROM hosts")
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/")
      Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_true
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_true
    end
    count.should eq 1
  end

  it "pings while every remote host is checking in" do
    count = 0
    handler = ->(context : HTTP::Server::Context) do
      count += 1
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (2, 'rack2', 'remote', 'online', ?)", clock.now - 30)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (3, 'rack3', 'remote', 'online', ?)", clock.now - 5)
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/")
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_true
    end
    count.should eq 1
  end

  it "stops pinging while a host is quiet and starts again once it checks in" do
    count = 0
    handler = ->(context : HTTP::Server::Context) do
      count += 1
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (2, 'rack2', 'remote', 'online', ?)", clock.now)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (3, 'rack3', 'remote', 'offline', ?)", clock.now - 121)
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/")
      Hotdish::Settings.set("deadman.interval_seconds", "60")
      Hotdish::Monitoring::DeadMan.quiet_hosts(clock.now).should eq ["rack3"]
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_false
      clock.advance(60)
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_false
      Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = ? WHERE id IN (2, 3)", clock.now)
      clock.advance(5)
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_true
    end
    count.should eq 1
  end

  it "uses the host offline threshold to decide a host has gone quiet" do
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (2, 'rack2', 'remote', 'online', ?)", clock.now - 200)
    Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_false
    MonitoringSpec.set_rule("host_offline", threshold: 300.0)
    Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_true
    MonitoringSpec.set_rule("host_offline", threshold: 300.0, enabled: false)
    Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_true
    clock.advance(200)
    Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_false
  end

  it "doesn't count the local host or a host that never connected" do
    Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = ? WHERE kind = 'local'", clock.now - 99999)
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, last_seen_at) VALUES (4, 'fresh', 'remote', 'offline', NULL)")
    Hotdish::Monitoring::DeadMan.healthy?(clock.now).should be_true
  end

  it "pings an explicit url for the remote agent" do
    handler = ->(context : HTTP::Server::Context) do
      context.response.print "ok"
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish::Monitoring::DeadMan.ping("http://127.0.0.1:#{port}/").should be_true
    end
    Hotdish::Monitoring::DeadMan.ping("nonsense").should be_false
  end

  it "reports failures without raising" do
    Hotdish::Settings.set("deadman.url", "http://127.0.0.1:1/ping")
    Hotdish::Monitoring::DeadMan.ping.should be_false
    handler = ->(context : HTTP::Server::Context) do
      context.response.status_code = 502
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/")
      Hotdish::Monitoring::DeadMan.ping.should be_false
    end
  end

  it "pings on the configured interval only" do
    Hotdish::Hosts.register(MonitoringSpec::StubHost.new)
    count = 0
    handler = ->(context : HTTP::Server::Context) do
      count += 1
      nil
    end
    MonitoringSpec.with_server(handler) do |port|
      Hotdish::Settings.set("deadman.url", "http://127.0.0.1:#{port}/")
      Hotdish::Settings.set("deadman.interval_seconds", "60")
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_true
      clock.advance(30)
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_false
      clock.advance(30)
      Hotdish::Monitoring::DeadMan.tick(clock.now).should be_true
    end
    count.should eq 2
  end
end
