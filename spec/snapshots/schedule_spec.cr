require "./support"

private def policy : Hotdish::Snapshots::Policy.class
  Hotdish::Snapshots::Policy
end

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "10.0.0.2")
end

describe Hotdish::Snapshots::Policy do
  it "uses the defaults until a vm overrides a field, and only that field" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    Hotdish::Settings.set("snapshot.frequency", "daily")
    Hotdish::Settings.set("snapshot.keep", "3")
    policy.custom?(vm.id).should be_false
    policy.effective(vm.id).should eq(policy.defaults)
    policy.save(vm, policy.parse({"keep" => "5", "frequency" => ""}), actor)
    policy.custom?(vm.id).should be_true
    effective = policy.effective(vm.id)
    effective.keep.should eq(5)
    effective.frequency.should eq("daily")
    Hotdish::Settings.set("snapshot.frequency", "hourly")
    Hotdish::Settings.set("snapshot.keep", "1")
    effective = policy.effective(vm.id)
    effective.frequency.should eq("hourly")
    effective.keep.should eq(5)
  end

  it "audits what changed and going back to defaults" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    policy.save(vm, policy.parse({"frequency" => "hourly", "running_only" => "no"}), actor)
    details = Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'snapshot.schedule' ORDER BY id DESC LIMIT 1", as: String)
    JSON.parse(details)["frequency"].as_s.should eq("default to hourly")
    JSON.parse(details)["running_only"].as_s.should eq("default to false")
    policy.save(vm, policy.parse({"frequency" => "hourly", "running_only" => "no"}), actor)
    SnapshotSpec.audit("snapshot.schedule").should eq(1)
    policy.reset(vm, actor)
    policy.custom?(vm.id).should be_false
    SnapshotSpec.audit("snapshot.schedule_reset").should eq(1)
    policy.reset(vm, actor)
    SnapshotSpec.audit("snapshot.schedule_reset").should eq(1)
  end

  it "refuses values out of range with plain messages" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    expect_raises(Hotdish::Snapshots::ValidationError, "Keep the last: pick 1 to 5. A VM can have at most 5 snapshots.") { policy.save(vm, policy.parse({"keep" => "6"}), actor) }
    expect_raises(Hotdish::Snapshots::ValidationError, "How often: pick off, hourly, daily or weekly.") { policy.parse({"frequency" => "sometimes"}) }
    expect_raises(Hotdish::Snapshots::ValidationError, "Hour: enter a whole number.") { policy.parse({"hour" => "two"}) }
    expect_raises(Hotdish::Snapshots::ValidationError, /Delete after \(days\): 2 days are shorter/) { policy.save(vm, policy.parse({"frequency" => "weekly", "max_age_days" => "2"}), actor) }
    policy.custom?(vm.id).should be_false
    SnapshotSpec.audit("snapshot.schedule", "failed").should eq(2)
  end

  it "keeps the most a vm can hold in step with the snapshot service" do
    Hotdish::Snapshots::Policy::KEEP_MAX.should eq(Hotdish::Snapshots::Service::MAX_PER_VM)
  end

  it "describes schedules in plain words" do
    base = Hotdish::Snapshots::Schedule.new("daily", 2, 0, 0, true, 3, 7, 0)
    base.summary.should eq("Every day at 02:00")
    base.copy_with(frequency: "hourly", minute: 15).summary.should eq("Every hour, 15 minutes past")
    base.copy_with(frequency: "hourly").summary.should eq("Every hour, on the hour")
    base.copy_with(frequency: "weekly", weekday: 6, hour: 23, minute: 30).summary.should eq("Every Saturday at 23:30")
    base.copy_with(frequency: "off").summary.should eq("Off")
    base.retention_text.should eq("Keeps the last 3 automatic snapshots, deletes them after 7 days, with no disk space limit.")
    base.copy_with(keep: 1, max_age_days: 0, max_gb: 20).retention_text.should eq("Keeps the last 1 automatic snapshot, using at most 20 GB of disk.")
  end
end

describe "snapshot schedule routes" do
  it "shows the schedule card with defaults, the honest notes and automatic badges" do
    host = SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    Hotdish::Settings.set("snapshot.frequency", "daily")
    host.add_snapshot("web01", SnapshotSpec::FIRST, "mine")
    host.add_snapshot("web01", SnapshotSpec::SECOND, "Automatic, daily")
    Hotdish::Snapshots::Store.mark_auto(vm.id, SnapshotSpec::SECOND)
    body = WebBrowser.session.get("/vms/web01?tab=protect").body
    body.should contain("Uses defaults")
    body.should contain("Every day at 02:00.")
    body.should contain("Keeps the last 3 automatic snapshots")
    body.should contain("Snapshots live on the same host as the VM, so a dead host takes them with it.")
    body.should contain("Each snapshot slows disk access a little for as long as it exists.")
    body.should contain("Snapshots move with the VM when you move it to another host.")
    body.should contain("Taking, deleting or rolling back to a snapshot makes the next backup a full one.")
    body.scan(/>Automatic</).size.should eq(1)
    body.should contain(%(href="/vms/web01/snapshot-schedule"))
    body.should_not contain("Go back to defaults")
  end

  it "shows why the last automatic snapshot was skipped" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    Hotdish::Snapshots::Store.skip(vm.id, Time.utc.to_unix, "its server is offline", false, Time.utc.to_unix)
    WebBrowser.session.get("/vms/web01?tab=protect").body.should contain("Skipped the last automatic snapshot because its server is offline.")
  end

  it "edits a vm's schedule, shows it as custom and goes back to defaults" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    browser = WebBrowser.session
    page = browser.get("/vms/web01/snapshot-schedule").body
    page.should contain("Snapshot schedule")
    page.should contain("Default (Off)")
    page.should contain("Default (3)")
    reply = browser.post("/vms/web01/snapshot-schedule", {"frequency" => "hourly", "minute" => "30", "keep" => "4", "max_gb" => "", "hour" => ""})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01?tab=protect")
    override = Hotdish::Snapshots::Policy.override(vm.id)
    override.frequency.should eq("hourly")
    override.minute.should eq(30)
    override.keep.should eq(4)
    override.max_gb.should be_nil
    tab = browser.get("/vms/web01?tab=protect").body
    tab.should contain("Custom")
    tab.should contain("Every hour, 30 minutes past.")
    tab.should contain("Go back to defaults")
    browser.get("/vms/web01/snapshot-schedule").body.should match(/<option value="hourly" selected>Every hour<\/option>/)
    reply = browser.post("/vms/web01/snapshot-schedule/reset", {"tab" => "protect"})
    reply.status.should eq(302)
    Hotdish::Snapshots::Policy.custom?(vm.id).should be_false
  end

  it "shows the error and keeps what was typed when a value is refused" do
    SnapshotSpec.setup
    WebHttp.vm("web01")
    reply = WebBrowser.session.post("/vms/web01/snapshot-schedule", {"frequency" => "weekly", "max_age_days" => "3"})
    reply.status.should eq(422)
    reply.body.should contain("3 days are shorter than the time between snapshots")
    reply.body.should match(/<option value="weekly" selected>Every week<\/option>/)
    reply.body.should contain(%(value="3"))
  end

  it "reads, sets and resets a vm's schedule over the api" do
    SnapshotSpec.setup
    vm = WebHttp.vm("web01")
    api = WebBrowser.token
    reply = api.get("/api/v1/vms/web01/snapshot-schedule")
    reply.status.should eq(200)
    reply.json["custom"].as_bool.should be_false
    reply.json["schedule"]["frequency"].as_s.should eq("off")
    reply.json["overrides"]["keep"].raw.should be_nil
    reply = api.post_json("/api/v1/vms/web01/snapshot-schedule", %({"frequency": "daily", "hour": 3, "keep": 2, "running_only": false}))
    reply.status.should eq(200)
    reply.json["custom"].as_bool.should be_true
    reply.json["schedule"]["hour"].as_i.should eq(3)
    reply.json["schedule"]["running_only"].as_bool.should be_false
    reply.json["overrides"]["keep"].as_i.should eq(2)
    reply.json["next_at"].as_i64.should be > Time.utc.to_unix
    api.post_json("/api/v1/vms/web01/snapshot-schedule", %({"keep": 8})).status.should eq(422)
    reply = api.post_json("/api/v1/vms/web01/snapshot-schedule/reset", "{}")
    reply.status.should eq(200)
    reply.json["custom"].as_bool.should be_false
    WebBrowser.token("read").post_json("/api/v1/vms/web01/snapshot-schedule", %({"keep": 2})).status.should eq(403)
    api.get("/api/v1/vms/nope/snapshot-schedule").status.should eq(404)
    Hotdish::Snapshots::Policy.custom?(vm.id).should be_false
  end
end
