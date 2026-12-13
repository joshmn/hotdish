require "./chain_web_spec"
require "../../src/hotdish/remote/agent_config"

private GB  = Hotdish::Backups::GIB
private DAY = 86_400_i64

private def entry(id : Int32, day : Int32, size : Int64 = 10_i64, parent : Int32? = nil) : Hotdish::Backups::Retention::Entry
  Hotdish::Backups::Retention::Entry.new(id.to_i64, Time.utc(2026, 1, 1, 3, 0, 0) + day.days, size, parent.try(&.to_i64))
end

private def policy(daily : Int32 = 7, weekly : Int32 = 0, monthly : Int32 = 0, age : Int32? = nil, limit : Int64? = nil) : Hotdish::Backups::Retention::Policy
  Hotdish::Backups::Retention::Policy.new(daily, weekly, monthly, age, limit)
end

private def plan(entries, policy, now : Time = Time.utc(2026, 6, 1), pinned = [] of Int64)
  Hotdish::Backups::Retention.plan(entries, policy, now, pinned, Time::Location::UTC)
end

private def schedule_flash(reply : RouteSupport::Reply) : String
  cookie = (reply.headers.get?("Set-Cookie") || [] of String).find(&.starts_with?("hotdish_flash=")) || return ""
  URI.decode_www_form(cookie.lchop("hotdish_flash=").split(';').first)
end

private def resize(id : Int64, bytes : Int64) : Nil
  Hotdish.db.writer.exec("UPDATE backups SET size_bytes = ? WHERE id = ?", bytes, id)
end

private def add_schedule_row(vm_id : Int64) : Nil
  Hotdish.db.writer.exec("INSERT INTO backup_schedules (vm_id) VALUES (?)", vm_id)
end

describe "retention plans" do
  it "keeps the newest backup of each month it's asked for" do
    list = (0...100).map { |day| entry(day + 1, day) }
    result = plan(list, policy(daily: 1, monthly: 3), Time.utc(2026, 4, 11))
    kept = list.map(&.id) - result.deletions
    kept.map { |id| list.find! { |item| item.id == id }.at.to_s("%m-%d") }.sort.should eq(["02-28", "03-31", "04-10"])
    result.over_size.should be_empty
  end

  it "deletes backups past the age limit even when a keep setting would keep them, but never the newest" do
    list = (0...40).map { |day| entry(day + 1, day) }
    now = list.last.at + 1.hour
    result = plan(list, policy(daily: 30, age: 10), now)
    result.doomed.size.should eq(30)
    result.doomed.first.should eq(30_i64)
    (list.map(&.id) - result.doomed).min.should eq(31_i64)
    only = [entry(1, 0)]
    plan(only, policy(age: 1), only.first.at + 400.days).deletions.should be_empty
  end

  it "keeps an old full backup past the age limit when a kept backup builds on it" do
    list = [entry(1, 0), entry(2, 1, parent: 1), entry(3, 30, parent: 2)]
    result = plan(list, policy(daily: 1, age: 5), list.last.at + 1.hour)
    result.deletions.should be_empty
  end

  it "deletes the oldest deletable backups first until the vm fits its space limit" do
    list = [entry(1, 0, 50_i64), entry(2, 1, 5_i64, 1), entry(3, 2, 5_i64, 2), entry(4, 3, 50_i64), entry(5, 4, 5_i64, 4)]
    result = plan(list, policy(daily: 30, limit: 70_i64))
    result.doomed.should be_empty
    result.over_size.should eq([3_i64, 2_i64, 1_i64])
    result.kept_bytes.should eq(55)
    result.stored_bytes.should eq(115)
    result.limit_unmet.should be_false
  end

  it "runs the space limit after the keep rules and the age limit" do
    list = [entry(1, 0, 40_i64), entry(2, 10, 40_i64), entry(3, 20, 40_i64), entry(4, 30, 40_i64)]
    result = plan(list, policy(daily: 30, age: 25, limit: 80_i64), list.last.at + 1.hour)
    result.doomed.should eq([1_i64])
    result.over_size.should eq([2_i64])
    result.deletions.should eq([1_i64, 2_i64])
  end

  it "says when the limit can't be met without breaking a kept backup" do
    list = [entry(1, 0, 50_i64), entry(2, 1, 5_i64, 1), entry(3, 3, 50_i64), entry(4, 4, 5_i64, 3)]
    result = plan(list, policy(daily: 30, limit: 40_i64))
    result.over_size.should eq([2_i64, 1_i64])
    result.kept_bytes.should eq(55)
    result.limit_unmet.should be_true
    alone = [entry(1, 0, 90_i64)]
    plan(alone, policy(limit: 10_i64)).limit_unmet.should be_true
    plan(alone, policy(limit: 10_i64)).deletions.should be_empty
  end

  it "never deletes what a running backup builds on to meet the limit" do
    list = [entry(1, 0, 50_i64), entry(2, 1, 5_i64, 1), entry(3, 2, 50_i64)]
    result = plan(list, policy(daily: 30, limit: 10_i64), pinned: [2_i64])
    result.deletions.should be_empty
    result.limit_unmet.should be_true
  end
end

describe "backup schedule defaults" do
  it "gives a vm with no settings of its own whatever Defaults says, and follows changes" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    add_schedule_row(vm_id)
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    schedule.all_defaults?.should be_true
    {schedule.frequency, schedule.hour, schedule.keep_daily, schedule.keep_weekly, schedule.keep_monthly, schedule.max_age_days, schedule.max_size_gb}.should eq({"daily", 3, 7, 4, 0, nil, nil})
    {"backup.frequency" => "weekly", "backup.hour" => "5", "backup.weekday" => "2", "backup.keep_daily" => "3", "backup.keep_monthly" => "6", "backup.max_age_days" => "400", "backup.max_size_gb" => "100", "backup.full_every_days" => "14"}.each { |key, value| Hotdish::Settings.set(key, value) }
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    {schedule.frequency, schedule.hour, schedule.weekday, schedule.keep_daily, schedule.keep_monthly, schedule.max_age_days, schedule.max_size_gb, schedule.full_every}.should eq({"weekly", 5, 2, 3, 6, 400, 100, 14})
    schedule.max_bytes.should eq(100_i64 * GB)
    Hotdish::Backups::Store.schedule(BackupSpecSupport.add_vm("web02")).frequency.should eq("weekly")
  end

  it "keeps a vm's own values in the parts it changed and the defaults in the rest" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    add_schedule_row(vm_id)
    Hotdish::Backups::Schedules.update(vm_id, "weekly", 4, 1, 10, 2, 14, ChainSupport.actor)
    Hotdish::Settings.set("backup.frequency", "off")
    Hotdish::Settings.set("backup.keep_daily", "2")
    Hotdish::Settings.set("backup.max_size_gb", "50")
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    {schedule.frequency, schedule.hour, schedule.keep_daily, schedule.max_size_gb}.should eq({"weekly", 4, 10, 50})
    schedule.uses_defaults.should eq({"timing" => false, "retention" => false, "size_limit" => true, "full_every" => true, "copy" => true})
    other = BackupSpecSupport.add_vm("web02")
    add_schedule_row(other)
    Hotdish.db.writer.exec("UPDATE backup_schedules SET updated_at = 1")
    Hotdish::Backups::Store.defaults_changed(["backup.keep_daily", "backup.max_size_gb"])
    Hotdish::Backups::Store.schedule_changed_at(other).should eq(1)
    Hotdish::Backups::Store.defaults_changed(["backup.hour"])
    Hotdish::Backups::Store.schedule_changed_at(vm_id).should eq(1)
    Hotdish::Backups::Store.schedule_changed_at(other).not_nil!.should be > 1
    Hotdish::Backups::Store.vms_using_defaults.should eq(2)
    back = Hotdish::Backups::Schedules.use_defaults(vm_id, ChainSupport.actor)
    back.all_defaults?.should be_true
    {back.frequency, back.keep_daily, back.drill_interval_days}.should eq({"off", 2, 14})
  end

  it "resolves inherited values before persisting and auditing the saved schedule" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    Hotdish::Settings.set("backup.frequency", "weekly")
    Hotdish::Settings.set("backup.hour", "5")
    Hotdish::Settings.set("backup.weekday", "2")
    current = Hotdish::Backups::Schedule.new(vm_id, "unused", 99, 99, -1, -1, 14, nil, -1, 0, 0, false, false, false)
    current.validate!
    saved = Hotdish::Backups::Schedules.save(current, ChainSupport.actor)
    saved.frequency.should eq("weekly")
    saved.summary.should eq("Tuesdays at 05:00")
    saved.drill_interval_days.should eq(14)
    saved.all_defaults?.should be_true
    target, raw = Hotdish.db.reader.query_one("SELECT target, details FROM audit_log WHERE action = 'backup.schedule' ORDER BY id DESC LIMIT 1", as: {String, String})
    target.should eq("vm:web01")
    details = JSON.parse(raw)
    details["summary"].as_s.should eq("Tuesdays at 05:00")
    details["drill_interval_days"].as_s.should eq("14")
    details["full_every_days"].as_s.should eq("default")
    details["uses_defaults"].as_s.should eq("timing retention size_limit full_every copy")
    current.frequency.should eq("unused")
  end

  it "checks a vm's own values" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    current = Hotdish::Backups::Store.schedule(vm_id)
    [
      current.copy_with(custom_retention: true, max_age_days: 0),
      current.copy_with(custom_retention: true, keep_monthly: 241),
      current.copy_with(custom_size: true, max_size_gb: 0),
      current.copy_with(custom_timing: true, frequency: "hourly"),
    ].each do |bad|
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.save(bad, ChainSupport.actor) }
    end
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules WHERE vm_id = ?", vm_id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.schedule'", as: Int64).should eq(0)
    saved = Hotdish::Backups::Schedules.save(current.copy_with(custom_size: true, max_size_gb: nil), ChainSupport.actor)
    saved.uses_defaults?("size_limit").should be_false
    Hotdish::Settings.set("backup.max_size_gb", "10")
    Hotdish::Backups::Store.schedule(vm_id).max_size_gb.should be_nil
  end

  it "keeps existing schedules as they were when upgrading, marking the ones that match the defaults" do
    db = Hotdish::Database.new(File.join(SpecSupport.tmpdir, "upgrade.db"))
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS.select { |migration| migration.version < 80 })
    Hotdish.db = db
    ids = {"plain" => 0_i64, "late" => 0_i64, "weekly" => 0_i64, "long" => 0_i64, "off" => 0_i64}
    ids.each_key { |name| ids[name] = BackupSpecSupport.add_vm(name) }
    db.writer.exec("INSERT INTO backup_schedules (vm_id, weekday) VALUES (?, 4)", ids["plain"])
    db.writer.exec("INSERT INTO backup_schedules (vm_id, hour, full_every_days) VALUES (?, 5, 3)", ids["late"])
    db.writer.exec("INSERT INTO backup_schedules (vm_id, frequency, weekday, keep_daily, keep_weekly) VALUES (?, 'weekly', 2, 7, 4)", ids["weekly"])
    db.writer.exec("INSERT INTO backup_schedules (vm_id, keep_daily, keep_weekly) VALUES (?, 14, 8)", ids["long"])
    db.writer.exec("INSERT INTO backup_schedules (vm_id, frequency) VALUES (?, 'off')", ids["off"])
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    after = ids.transform_values { |id| Hotdish::Backups::Store.schedule(id) }
    after["plain"].uses_defaults.should eq({"timing" => true, "retention" => true, "size_limit" => true, "full_every" => true, "copy" => true})
    after["late"].uses_defaults.should eq({"timing" => false, "retention" => true, "size_limit" => true, "full_every" => false, "copy" => true})
    after["weekly"].uses_defaults?("timing").should be_false
    after["weekly"].uses_defaults?("retention").should be_true
    after["long"].uses_defaults?("timing").should be_true
    after["long"].uses_defaults?("retention").should be_false
    after["off"].uses_defaults?("timing").should be_false
    {after["late"].hour, after["late"].full_every}.should eq({5, 3})
    {after["weekly"].frequency, after["weekly"].weekday}.should eq({"weekly", 2})
    {after["long"].keep_daily, after["long"].keep_weekly, after["long"].keep_monthly}.should eq({14, 8, 0})
    after["off"].off?.should be_true
    after.each_value do |schedule|
      schedule.max_age_days.should be_nil
      schedule.max_size_gb.should be_nil
    end
    db.reader.query_one("SELECT COUNT(*) FROM alert_rules WHERE key IN ('backup_size_limit', 'backup_storage_warning')", as: Int64).should eq(2)
    Hotdish::Settings.set("backup.hour", "1")
    Hotdish::Backups::Store.schedule(ids["late"]).hour.should eq(5)
    Hotdish::Backups::Store.schedule(ids["plain"]).hour.should eq(1)
  end
end

describe "pruning with a space limit" do
  it "deletes the oldest deletable backups to fit and raises an alert when it can't" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    old_full = ChainSupport.record(vm_id, now - 3 * DAY)
    old_change = ChainSupport.record(vm_id, now - 2 * DAY, old_full)
    full = ChainSupport.record(vm_id, now - DAY)
    change = ChainSupport.record(vm_id, now, full)
    {old_full => 2_i64, old_change => 1_i64, full => 2_i64, change => 1_i64}.each { |id, gb| resize(id, gb * GB) }
    current = Hotdish::Backups::Store.schedule(vm_id)
    Hotdish::Backups::Store.save_schedule(current.copy_with(custom_size: true, max_size_gb: 4))
    entries = Hotdish::Backups::Pruner.entries_for(vm_id)
    Hotdish::Backups::Pruner.doomed(vm_id, entries, Hotdish::Backups::Store.schedule(vm_id)).should eq([old_change, old_full])
    Hotdish::Backups::Store.mark_pruned(old_change)
    Hotdish::Backups::Store.mark_pruned(old_full)
    Hotdish::Backups::Store.save_schedule(current.copy_with(custom_size: true, max_size_gb: 2))
    Hotdish::Backups::Pruner.doomed(vm_id, Hotdish::Backups::Pruner.entries_for(vm_id), Hotdish::Backups::Store.schedule(vm_id)).should be_empty
    Hotdish::Backups::Pruner.run(vm_id, "web01", Hotdish::Jobs::MemoryReporter.new)
    fired = BackupSpecSupport.fired("backup_size_limit")
    fired.size.should eq(1)
    fired.first.subject.should eq("vm:web01")
    fired.first.message.should eq("web01's backups use 3 GB, over its 2 GB limit, and nothing more can be deleted without breaking a backup you're keeping")
    BackupSpecSupport.mark_alerts
    Hotdish::Backups::Store.save_schedule(current.copy_with(custom_size: true, max_size_gb: 10))
    Hotdish::Backups::Pruner.run(vm_id, "web01", Hotdish::Jobs::MemoryReporter.new)
    BackupSpecSupport.fired("backup_size_limit").should be_empty
    BackupSpecSupport.resolved?("backup_size_limit").should be_true
  end

  it "keeps what a running backup builds on" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - 2 * DAY)
    newer = ChainSupport.record(vm_id, now - DAY)
    {full => 5_i64, newer => 5_i64}.each { |id, gb| resize(id, gb * GB) }
    running = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261203T030000Z-900/")
    Hotdish.db.writer.exec("UPDATE backups SET parent_id = ? WHERE id = ?", full, running)
    current = Hotdish::Backups::Store.schedule(vm_id)
    Hotdish::Backups::Store.save_schedule(current.copy_with(custom_size: true, max_size_gb: 1))
    Hotdish::Backups::Pruner.doomed(vm_id, Hotdish::Backups::Pruner.entries_for(vm_id), Hotdish::Backups::Store.schedule(vm_id)).should be_empty
  end
end

describe "pruning around restores and drills" do
  it "keeps a backup a running restore or drill is reading, and what it builds on" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - 3 * DAY)
    change = ChainSupport.record(vm_id, now - 2 * DAY, full)
    ChainSupport.record(vm_id, now - DAY)
    current = Hotdish::Backups::Store.schedule(vm_id)
    Hotdish::Backups::Store.save_schedule(current.copy_with(custom_retention: true, keep_daily: 1, keep_weekly: 0))
    doomed = -> { Hotdish::Backups::Pruner.doomed(vm_id, Hotdish::Backups::Pruner.entries_for(vm_id), Hotdish::Backups::Store.schedule(vm_id)) }
    doomed.call.should eq([change, full])
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (1, 'restore', 'running', ?, 'josh')", {"backup_id" => change.to_s, "mode" => "new"}.to_json).last_insert_id
    doomed.call.should be_empty
    Hotdish::Backups::Pruner.reading(vm_id).should eq(Set{change, full})
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded' WHERE id = ?", job)
    doomed.call.should eq([change, full])
    Hotdish.db.writer.exec("INSERT INTO drills (vm_id, backup_id, status) VALUES (?, ?, 'running')", vm_id, full)
    doomed.call.should eq([change])
    Hotdish::Backups::Pruner.reading(vm_id).should eq(Set{full})
  end
end

describe "storage checks" do
  it "warns when everything stored passes the warning and clears a size alert once a vm fits" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id = ChainSupport.record(vm_id, Time.utc.to_unix)
    resize(id, 3_i64 * GB)
    Hotdish::Backups::Scheduler.check_storage
    BackupSpecSupport.fired("backup_storage_warning").should be_empty
    Hotdish::Settings.set("backup.warn_total_gb", "2")
    Hotdish::Backups::Scheduler.check_storage
    warning = BackupSpecSupport.fired("backup_storage_warning")
    warning.size.should eq(1)
    warning.first.message.should eq("backups use 3 GB in S3, over the 2 GB warning set on Defaults")
    BackupSpecSupport.mark_alerts
    Hotdish::Monitoring::Alerts.fire(Hotdish::Backups::Pruner::SIZE_ALERT, "vm:web01", "web01's backups are over their limit", 1_i64)
    Hotdish::Settings.set("backup.warn_total_gb", "")
    Hotdish::Settings.set("backup.max_size_gb", "1")
    Hotdish::Backups::Scheduler.check_storage
    resolved = BackupSpecSupport.resolved.map(&.rule_key)
    resolved.should contain("backup_storage_warning")
    resolved.should_not contain("backup_size_limit")
    Hotdish::Settings.set("backup.max_size_gb", "5")
    BackupSpecSupport.mark_alerts
    Hotdish::Backups::Scheduler.check_storage
    BackupSpecSupport.resolved.map(&.rule_key).should contain("backup_size_limit")
  end
end

describe "config sync with schedule defaults" do
  it "sends agents the values each vm actually uses" do
    BackupSpecSupport.reset
    BackupSpecSupport.configure_s3
    rack = BackupSpecSupport.add_host("rack")
    plain = BackupSpecSupport.add_vm("web01", rack)
    own = BackupSpecSupport.add_vm("web02", rack)
    add_schedule_row(plain)
    add_schedule_row(own)
    Hotdish::Backups::Schedules.update(own, "daily", 2, 0, 7, 4, 30, ChainSupport.actor, 3)
    Hotdish::Settings.set("backup.frequency", "weekly")
    Hotdish::Settings.set("backup.hour", "6")
    Hotdish::Settings.set("backup.weekday", "5")
    Hotdish::Settings.set("backup.full_every_days", "10")
    entries = Hotdish::Remote::ConfigBuilder.schedules(rack).to_h { |entry| {entry.vm_name, entry} }
    {entries["web01"].frequency, entries["web01"].hour, entries["web01"].weekday, entries["web01"].full_every_days}.should eq({"weekly", 6, 5, 10})
    {entries["web02"].frequency, entries["web02"].hour, entries["web02"].full_every_days}.should eq({"daily", 2, 3})
    Hotdish::Settings.set("backup.frequency", "off")
    Hotdish::Remote::ConfigBuilder.schedules(rack).map(&.vm_name).should eq(["web02"])
  end
end

describe "schedule pages and api" do
  it "saves each part as the defaults or the vm's own from the form" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    add_schedule_row(vm_id)
    form = "timing=defaults&frequency=weekly&hour=9&weekday=1&retention=custom&keep_daily=5&keep_weekly=2&keep_monthly=6&max_age_days=365&size_limit=custom&max_size_gb=100&full_every=defaults&full_every_days=2&drill_interval_days=14"
    schedule_flash(RouteSupport.call("POST", "/backups/vms/web01/schedule", form)).should contain("Schedule saved.")
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    schedule.uses_defaults.should eq({"timing" => true, "retention" => false, "size_limit" => false, "full_every" => true, "copy" => true})
    {schedule.frequency, schedule.keep_daily, schedule.keep_monthly, schedule.max_age_days, schedule.max_size_gb, schedule.full_every_days, schedule.drill_interval_days}.should eq({"daily", 5, 6, 365, 100, nil, 14})
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "retention=custom&keep_daily=5&keep_weekly=2&keep_monthly=6&max_age_days=&size_limit=custom&max_size_gb=")
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    {schedule.max_age_days, schedule.max_size_gb, schedule.uses_defaults?("size_limit")}.should eq({nil, nil, false})
    schedule_flash(RouteSupport.call("POST", "/backups/vms/web01/schedule", "retention=custom&keep_daily=5&max_age_days=soon")).should contain("Age limit has to be a number of days")
    schedule_flash(RouteSupport.call("POST", "/backups/vms/web01/schedule", "full_every=custom&full_every_days=")).should contain("Enter the number of days between full backups")
    reply = RouteSupport.call("POST", "/backups/vms/web01/schedule/defaults", "")
    reply.status.should eq(302)
    schedule_flash(reply).should contain("web01 uses the backup defaults again.")
    Hotdish::Backups::Store.schedule(vm_id).all_defaults?.should be_true
    Hotdish::Backups::Store.schedule(vm_id).drill_interval_days.should eq(14)
  end

  it "sends the old schedule page to the protect tab and saves back there" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    add_schedule_row(vm_id)
    reply = RouteSupport.call("GET", "/backups/vms/web01")
    reply.status.should eq(301)
    reply.headers["Location"].should eq("/vms/web01/protect#schedule")
    saved = RouteSupport.call("POST", "/backups/vms/web01/schedule", "timing=custom&frequency=weekly&weekday=1&hour=4&retention=defaults&size_limit=defaults&full_every=defaults&drill_interval_days=0")
    saved.status.should eq(302)
    saved.headers["Location"].should eq("/vms/web01/protect#schedule")
    reset = RouteSupport.call("POST", "/backups/vms/web01/schedule/defaults", "")
    reset.headers["Location"].should eq("/vms/web01/protect#schedule")
  end

  it "lets a vm stream its backups from the form and the api, and go back to the default" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "copy=custom&copy_method=stream")
    Hotdish::Backups::Store.schedule(vm_id).stream?.should be_true
    Hotdish::Remote::ConfigBuilder.schedules(1_i64).find! { |entry| entry.vm_name == "web01" }.stream.should be_true
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "copy=defaults&copy_method=stream")
    Hotdish::Backups::Store.schedule(vm_id).copy_method.should be_nil
    Hotdish::Settings.set("backup.copy_method", "stream")
    Hotdish::Backups::Store.schedule(vm_id).stream?.should be_true
    schedule_flash(RouteSupport.call("POST", "/backups/vms/web01/schedule", "copy=custom&copy_method=carrier-pigeon")).should contain("host or stream")
  end

  it "reads and changes a schedule over the api and says which parts come from the defaults" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    add_schedule_row(vm_id)
    body = RouteSupport.call("GET", "/api/v1/vms/web01/backups/schedule", json: true, token: true).json["schedule"]
    body["uses_defaults"].as_h.transform_values(&.as_bool).should eq({"timing" => true, "retention" => true, "size_limit" => true, "full_every" => true, "copy" => true})
    body["keep_monthly"].as_i.should eq(0)
    body["max_age_days"].raw.should be_nil
    body["full_every"].as_i.should eq(7)
    reply = RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"keep_monthly": 6, "max_size_gb": 50}), json: true, token: true)
    reply.status.should eq(200)
    updated = reply.json["schedule"]
    updated["keep_monthly"].as_i.should eq(6)
    updated["keep_daily"].as_i.should eq(7)
    updated["max_size_gb"].as_i.should eq(50)
    updated["uses_defaults"]["retention"].as_bool.should be_false
    updated["uses_defaults"]["size_limit"].as_bool.should be_false
    updated["uses_defaults"]["timing"].as_bool.should be_true
    RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"uses_defaults": {"retention": true}}), json: true, token: true).json["schedule"]["keep_monthly"].as_i.should eq(0)
    bad = RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"uses_defaults": {"retention": true}, "keep_daily": 3}), json: true, token: true)
    bad.status.should eq(422)
    bad.json["error"].as_s.should eq("retention is set to use the defaults, so keep_daily can't be set with it")
    RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"max_size_gb": "big"}), json: true, token: true).status.should eq(422)
    RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"max_age_days": 0}), json: true, token: true).status.should eq(422)
    RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"uses_defaults": "yes"}), json: true, token: true).status.should eq(422)
    RouteSupport.call("PUT", "/api/v1/vms/nope/backups/schedule", %({}), json: true, token: true).status.should eq(404)
    all = RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", %({"uses_defaults": true}), json: true, token: true).json["schedule"]
    all["uses_defaults"].as_h.values.map(&.as_bool).uniq.should eq([true])
    listed = RouteSupport.call("GET", "/api/v1/vms/web01/backups", json: true, token: true).json["schedule"]
    listed["uses_defaults"]["size_limit"].as_bool.should be_true
    listed["max_size_gb"].raw.should be_nil
  end
end
