require "./support/http"
require "../../src/hotdish/web/presenters/vm_events"

private NOW = 1_800_000_000_i64

private def audit(ts : Int64, action : String, target : String, actor : String = "josh", details : Hash(String, String) = {} of String => String, result : String = "ok") : Nil
  Hotdish.db.writer.exec(
    "INSERT INTO audit_log (ts, actor, action, target, details, result, prev_hash, hash) VALUES (?, ?, ?, ?, ?, ?, 'p', 'h')",
    ts, actor, action, target, details.to_json, result
  )
end

private def events(vm : Hotdish::VMs::VM, from : Int64 = NOW - 86_400, to : Int64 = NOW) : Array(Hotdish::Web::Presenters::VmEvents::Event)
  Hotdish::Web::Presenters::VmEvents.for(vm, from, to)
end

describe Hotdish::Web::Presenters::VmEvents do
  before_each do
    WebHttp.setup
  end

  it "reads audit rows for both the bare name and the vm: target and sorts oldest first" do
    vm = WebHttp.vm("web01")
    audit(NOW - 100, "vm.reboot", "web01")
    audit(NOW - 300, "backup.restored", "vm:web01", details: {"mode" => "in_place"})
    audit(NOW - 200, "vm.stop", "web02")
    found = events(vm)
    found.map(&.label).should eq(["Restored from a backup by josh", "Rebooted by josh"])
    found.map(&.kind).should eq(["restore", "power"])
    found.map(&.ts).should eq([NOW - 300, NOW - 100])
  end

  it "labels every action in plain english and skips failed rows and other actions" do
    vm = WebHttp.vm("web01")
    audit(NOW - 900, "vm.start", "web01")
    audit(NOW - 800, "vm.stop", "web01")
    audit(NOW - 700, "vm.force_off", "web01", actor: "system")
    audit(NOW - 600, "vm.resize", "web01", details: {"vcpus" => "", "ram_mb" => "", "disk_gb" => "80", "restart" => "false"})
    audit(NOW - 500, "vm.resize", "web01", details: {"vcpus" => "4", "ram_mb" => "8192", "disk_gb" => "", "restart" => "true"})
    audit(NOW - 400, "vm.disk_add", "web01", details: {"disk" => "data", "size_gb" => "50"})
    audit(NOW - 300, "vm.disk_grow", "web01", details: {"disk" => "data", "size_gb" => "100"})
    audit(NOW - 200, "vm.disk_remove", "web01", details: {"disk" => "data"})
    audit(NOW - 150, "vm.moved", "web01", details: {"from" => "a", "to" => "pv-02"})
    audit(NOW - 120, "vm.reboot", "web01", result: "failed")
    audit(NOW - 110, "vm.dns", "web01")
    found = events(vm)
    found.map(&.label).should eq([
      "Started by josh",
      "Stopped by josh",
      "Forced off",
      "Disk resized to 80 GB by josh",
      "Resized to 4 vCPU, 8 GB RAM by josh",
      "Disk data added, 50 GB by josh",
      "Disk data grown to 100 GB by josh",
      "Disk data removed by josh",
      "Moved to pv-02 by josh",
    ])
    found.map(&.kind).should eq(["power", "power", "power", "resize", "resize", "disk", "disk", "disk", "move"])
  end

  it "uses the backups table and ignores backup.complete from the audit log" do
    vm = WebHttp.vm("web01")
    audit(NOW - 500, "backup.complete", "vm:web01", details: {"backup_id" => "1"})
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'p1', 'succeeded', 1572864, ?, ?)", vm.id, NOW - 560, NOW - 500)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'p2', 'failed', ?, ?)", vm.id, NOW - 400, NOW - 390)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at) VALUES (1, ?, 'web01', 'manual', 'p3', 'running', ?)", vm.id, NOW - 10)
    found = events(vm)
    found.map(&.label).should eq(["Backup finished, 1.5 MB", "Backup failed"])
    found.map(&.kind).should eq(["backup", "backup"])
    found.first.href.should eq("/vms/web01/protect#backups")
  end

  it "uses snapshot_runs for automatic snapshots and the audit log for manual ones" do
    vm = WebHttp.vm("web01")
    audit(NOW - 800, "snapshot.created", "web01", details: {"snapshot" => "before-upgrade"})
    audit(NOW - 700, "snapshot.created", "web01", actor: "system", details: {"snapshot" => "auto-1", "automatic" => "yes"})
    audit(NOW - 600, "snapshot.reverted", "web01", details: {"snapshot" => "before-upgrade"})
    Hotdish.db.writer.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, finished_at, status, snapshot) VALUES (?, ?, ?, ?, 'succeeded', 'auto-1')", vm.id, NOW - 720, NOW - 710, NOW - 700)
    Hotdish.db.writer.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, finished_at, status) VALUES (?, ?, ?, ?, 'failed')", vm.id, NOW - 300, NOW - 290, NOW - 280)
    Hotdish.db.writer.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, status) VALUES (?, ?, ?, 'skipped')", vm.id, NOW - 200, NOW - 200)
    found = events(vm)
    found.map(&.label).should eq([
      "Snapshot before-upgrade taken by josh",
      "Automatic snapshot auto-1 taken",
      "Rolled back to snapshot before-upgrade by josh",
      "Automatic snapshot failed",
    ])
    found.map(&.kind).uniq!.should eq(["snapshot"])
  end

  it "includes the last crash and respects the window" do
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET last_crash_at = ?, last_crash_kind = 'watchdog' WHERE id = ?", NOW - 50, vm.id)
    events(vm).map(&.kind).should eq(["crash"])
    events(vm).first.label.should contain("watchdog")
    events(vm, NOW - 40, NOW).should be_empty
    Hotdish.db.writer.exec("UPDATE vms SET last_crash_kind = NULL WHERE id = ?", vm.id)
    events(vm).first.label.should eq("Crashed and restarted")
  end

  it "keeps the newest 200 and returns them oldest first" do
    vm = WebHttp.vm("web01")
    230.times { |index| audit(NOW - 1000 + index, "vm.reboot", "web01") }
    found = events(vm)
    found.size.should eq(200)
    found.first.ts.should eq(NOW - 1000 + 30)
    found.last.ts.should eq(NOW - 1000 + 229)
    found.map(&.ts).should eq(found.map(&.ts).sort!)
  end

  it "defaults to the last day and rejects bad or long spans" do
    Hotdish::Web::Presenters::VmEvents.window(nil, nil, NOW).should eq({NOW - 86_400, NOW})
    Hotdish::Web::Presenters::VmEvents.window("100", "200", NOW).should eq({100_i64, 200_i64})
    Hotdish::Web::Presenters::VmEvents.window("1799990000", nil, NOW).should eq({1_799_990_000_i64, NOW})
    Hotdish::Web::Presenters::VmEvents.window(nil, "500000", NOW).should eq({500_000_i64 - 86_400, 500_000_i64})
    Hotdish::Web::Presenters::VmEvents.window("0", (120 * 86_400).to_s, NOW).should eq({0_i64, 120_i64 * 86_400})
    expect_raises(Hotdish::Web::Presenters::VmEvents::SpanError, "120 days") { Hotdish::Web::Presenters::VmEvents.window("0", (120 * 86_400 + 1).to_s, NOW) }
    expect_raises(Hotdish::Web::Presenters::VmEvents::SpanError, "before") { Hotdish::Web::Presenters::VmEvents.window("200", "100", NOW) }
    expect_raises(Hotdish::Web::Presenters::VmEvents::SpanError, "unix timestamp") { Hotdish::Web::Presenters::VmEvents.window("soon", nil, NOW) }
  end
end

describe "vm events over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "returns the events as JSON for a session" do
    WebHttp.vm("web01")
    now = Time.utc.to_unix
    audit(now, "vm.reboot", "web01")
    reply = WebBrowser.session.get("/api/v1/vms/web01/events")
    reply.status.should eq(200)
    reply.json["events"].as_a.size.should eq(1)
    reply.json["events"][0]["kind"].as_s.should eq("power")
    reply.json["events"][0]["label"].as_s.should eq("Rebooted by josh")
    reply.json["events"][0]["ts"].as_i64.should eq(now)
    reply.json["events"][0]["href"].raw.should be_nil
    WebBrowser.session.get("/api/v1/vms/web01/events?from=#{now + 30}&to=#{now + 60}").json["events"].as_a.should be_empty
  end

  it "answers 400 for a span over 120 days and 404 for an unknown VM" do
    WebHttp.vm("web01")
    now = Time.utc.to_unix
    reply = WebBrowser.session.get("/api/v1/vms/web01/events?from=#{now - 121 * 86_400}&to=#{now}")
    reply.status.should eq(400)
    reply.json["error"].as_s.should contain("120 days")
    WebBrowser.session.get("/api/v1/vms/web01/events?from=abc").status.should eq(400)
    WebBrowser.session.get("/api/v1/vms/nope/events").status.should eq(404)
  end

  it "needs a login" do
    WebHttp.vm("web01")
    WebBrowser.new.get("/api/v1/vms/web01/events").status.should_not eq(200)
  end
end

describe "vm events for a reused name" do
  before_each do
    WebHttp.setup
  end

  it "leaves out what happened to an older VM with the same name" do
    vm = WebHttp.vm("web01")
    audit(vm.created_at - 3600, "vm.reboot", "web01")
    audit(vm.created_at + 5, "vm.reboot", "web01")
    events = Hotdish::Web::Presenters::VmEvents.for(vm, vm.created_at - 7200, vm.created_at + 60)
    events.size.should eq(1)
  end
end
