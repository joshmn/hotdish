require "../spec_helper"

describe Hotdish::Database do
  it "applies migrations once" do
    Hotdish.db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM schema_migrations").should eq(Hotdish::CONTROLLER_MIGRATIONS.size)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM images").should eq(20)
  end

  it "splits trigger bodies as one statement" do
    sql = "CREATE TABLE a (x INT);\nCREATE TRIGGER t BEFORE UPDATE ON a\nBEGIN\n  SELECT RAISE(ABORT, 'no');\nEND;\nINSERT INTO a VALUES (1);"
    Hotdish::Database.statements(sql).size.should eq(3)
  end
end

describe Hotdish::SecretBox do
  it "round trips and rejects tampering" do
    box = Hotdish::SecretBox.new(Random::Secure.random_bytes(32))
    sealed = box.encrypt("hunter2")
    sealed.should_not contain("hunter2")
    box.decrypt(sealed).should eq("hunter2")
    tampered = sealed[0..-3] + (sealed[-2] == 'A' ? "B" : "A") + sealed[-1]
    expect_raises(Hotdish::SecretBox::Error) { box.decrypt(tampered) }
  end
end

describe Hotdish::Settings do
  it "falls back to defaults and stores secrets encrypted" do
    Hotdish::Settings.int("vm.vcpus").should eq(2)
    Hotdish::Settings.set("vm.vcpus", "4")
    Hotdish::Settings.int("vm.vcpus").should eq(4)
    Hotdish::Settings.set_secret("s3.secret_key", "abc123")
    Hotdish.db.reader.scalar("SELECT value FROM settings WHERE key = 's3.secret_key'").as(String).should_not contain("abc123")
    Hotdish::Settings.secret("s3.secret_key").should eq("abc123")
    expect_raises(ArgumentError) { Hotdish::Settings.get("s3.secret_key") }
  end
end

describe Hotdish::Audit do
  it "chains hashes, verifies, and refuses updates and recent deletes" do
    3.times { |i| Hotdish::Audit.record("vm.start", target: "web0#{i}") }
    Hotdish::Audit.verify.should be_nil
    expect_raises(Exception, /append-only/) { Hotdish.db.writer.exec("UPDATE audit_log SET actor = 'x'") }
    expect_raises(Exception, /retention/) { Hotdish.db.writer.exec("DELETE FROM audit_log") }
  end

  it "detects a broken chain" do
    2.times { Hotdish::Audit.record("login") }
    Hotdish.db.writer.exec("DROP TRIGGER audit_log_no_update")
    Hotdish.db.writer.exec("UPDATE audit_log SET actor = 'mallory' WHERE id = 1")
    Hotdish::Audit.verify.should eq(1)
  end
end

describe Hotdish::Jobs do
  it "runs a job, records logs and status, and publishes events" do
    sub = Hotdish::Events.hub.subscribe
    id = Hotdish::Jobs.enqueue("test", host_id: 1_i64, actor: "spec") do |reporter|
      reporter.log("hello")
      reporter.progress("copy", bytes_done: 50_i64, bytes_total: 100_i64, rate: 10_i64)
    end
    Hotdish::Events.hub.listen(sub, "job:#{id}")
    Hotdish::Jobs.wait_for_idle(2.seconds).should be_true
    job = Hotdish::Jobs.find(id).not_nil!
    job.status.should eq("succeeded")
    job.log.should contain("hello")
    job.percent.should eq(50.0)
    job.eta_seconds.should eq(5)
    Hotdish::Events.hub.unsubscribe(sub)
  end

  it "marks failures and cancellations" do
    failed = Hotdish::Jobs.enqueue("boom", host_id: 1_i64, actor: "spec") { |_| raise "kaboom" }
    cancelled = Hotdish::Jobs.enqueue("slow", host_id: 1_i64, actor: "spec") do |reporter|
      20.times { sleep 10.milliseconds; reporter.check_cancelled! }
    end
    Fiber.yield
    Hotdish::Jobs.cancel(cancelled)
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Jobs.find(failed).not_nil!.error.should eq("kaboom")
    Hotdish::Jobs.find(cancelled).not_nil!.status.should eq("cancelled")
  end
end

describe Hotdish::Shell do
  it "redacts secrets in errors" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("tailscale", ["up"], stderr: "bad key tskey-secret", exit_code: 1)
    error = expect_raises(Hotdish::Shell::Error) do
      Hotdish::Shell.run!("tailscale", ["up", "--auth-key=tskey-secret"], redact: ["tskey-secret"])
    end
    error.message.not_nil!.should_not contain("tskey-secret")
  end
end

describe Hotdish::Shell::ProcessRunner do
  it "kills a command that runs past its timeout" do
    runner = Hotdish::Shell::ProcessRunner.new
    result = runner.run("sleep", ["5"], nil, nil, 200.milliseconds)
    result.exit_code.should eq(124)
    result.duration.should be < 2.seconds
  end

  it "returns normally inside the timeout" do
    result = Hotdish::Shell::ProcessRunner.new.run("echo", ["hi"], nil, nil, 5.seconds)
    result.stdout.should eq("hi\n")
    result.exit_code.should eq(0)
  end
end

describe "Hotdish::Shell::ProcessRunner output capture" do
  it "captures stdout, stderr, stdin and exit codes without a timeout" do
    runner = Hotdish::Shell::ProcessRunner.new
    runner.run("seq", ["1", "200000"], nil, nil).stdout.bytesize.should eq(1288895)
    runner.run("cat", [] of String, "hello from stdin", nil).stdout.should eq("hello from stdin")
    result = runner.run("sh", ["-c", "echo out; echo err >&2; exit 3"], nil, nil)
    {result.stdout, result.stderr, result.exit_code}.should eq({"out\n", "err\n", 3})
  end
end

describe Hotdish::Runtime do
  it "reads a changing interval before every wait" do
    gap = 200.milliseconds
    ticks = [] of Time::Instant
    Hotdish::Runtime.every(-> { gap }, "spec-every") do
      ticks << Time.instant
      gap = 10.milliseconds if ticks.size == 2
    end
    deadline = Time.instant + 5.seconds
    until ticks.size >= 10 || Time.instant > deadline
      sleep 10.milliseconds
    end
    Hotdish::Runtime.stop!
    sleep 30.milliseconds
    Hotdish::Runtime.reset!
    ticks.size.should be >= 10
    (ticks[1] - ticks[0]).should be >= 150.milliseconds
  end
end
