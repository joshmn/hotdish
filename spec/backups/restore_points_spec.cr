require "./routes_spec"

private alias Presenter = Hotdish::Web::Presenters::BackupsPresenter

private UTC_ZONE = Time::Location::UTC
private NOW      = Time.utc(2026, 12, 8, 12, 0, 0)
private NO_RATES = {} of Int64 => Presenter::HostRate

private def at(text : String) : Int64
  Time.parse_utc(text, "%Y-%m-%d %H:%M").to_unix
end

private def stored(id : Int64, started : Int64, status : String = "succeeded", incremental : Bool = false, parent : Int64? = nil) : Hotdish::Backups::Backup
  Hotdish::Backups::Backup.new(id, 1_i64, 1_i64, "web01", "scheduled", "hotdish/web01/#{id}/", status, 1_048_576_i64, "0" * 64, 65_000_i64, "{}", nil, nil, started, started + 60, parent, incremental)
end

private def item(backup : Hotdish::Backups::Backup, chain : Presenter::ChainInfo? = nil) : Presenter::Item
  Presenter::Item.new(backup, nil, chain)
end

private def row(name : String, created : Int64, automatic : Bool = false, description : String = "") : Hotdish::Web::Presenters::SnapshotsPresenter::Row
  info = Hotdish::HostTypes::SnapshotInfo.new(name, description, created, "running", 3_000_000_000_i64)
  Hotdish::Web::Presenters::SnapshotsPresenter::Row.new(name, info, nil, false, automatic)
end

private def restore_job(host_id : Int64, kind : String, status : String, bytes : Int64, seconds : Int64, finished : Int64 = 1_800_000_000_i64) : Nil
  Hotdish.db.writer.exec(
    "INSERT INTO jobs (host_id, kind, status, bytes_total, params, actor, started_at, finished_at) VALUES (?, ?, ?, ?, '{}', 'josh', ?, ?)",
    host_id, kind, status, bytes, finished - seconds, finished
  )
end

describe "restore points" do
  it "merges backups and snapshots newest first and groups them by local day" do
    full = stored(1_i64, at("2026-12-01 01:00"))
    later = stored(2_i64, at("2026-12-08 01:00"), incremental: true, parent: 1_i64)
    second = stored(3_i64, at("2026-12-06 01:20"))
    items = [item(later), item(second), item(full)]
    rows = [row("hd-1", at("2026-12-07 16:05")), row("hd-2", at("2026-12-08 09:30"), automatic: true), row("hd-0", at("2025-12-31 23:50"))]
    listing = Presenter.listing(items, rows, nil, false, NOW, UTC_ZONE)
    listing.days.map(&.label).should eq(["Today", "Yesterday", "Dec 6", "Dec 1", "Dec 31, 2025"])
    listing.days[0].points.map(&.at).should eq([at("2026-12-08 09:30"), at("2026-12-08 01:00")])
    listing.days[0].points.map(&.kind).should eq(["snapshot", "backup"])
    listing.days[1].points.first.snapshot.try(&.name).should eq("hd-1")
    listing.days[2].points.first.backup_id.should eq(3_i64)
    listing.backups.should eq(3)
    listing.snapshots.should eq(3)
    listing.days.flat_map(&.points).map(&.position).should eq((0..5).to_a)
  end

  it "lists a running backup that has no row yet at the time its job started" do
    job = Hotdish::Jobs::Job.new(7_i64, 1_i64, 1_i64, "web01", "backup", "running", "upload", 40.0, nil, nil, nil, nil, "{}", nil, "", "admin", at("2026-12-08 11:00"), at("2026-12-08 11:00"), nil)
    listing = Presenter.listing([Presenter::Item.new(nil, job), item(stored(1_i64, at("2026-12-08 01:00")))], [] of Hotdish::Web::Presenters::SnapshotsPresenter::Row, nil, false, NOW, UTC_ZONE)
    listing.days.size.should eq(1)
    listing.days.first.points.map { |point| point.backup.try(&.running?) }.should eq([true, false])
    listing.days.first.points.first.backup_id.should be_nil
  end

  it "puts a backup ahead of a snapshot taken in the same second" do
    stamp = at("2026-12-08 01:00")
    listing = Presenter.listing([item(stored(1_i64, stamp))], [row("hd-1", stamp)], nil, false, NOW, UTC_ZONE)
    listing.days.first.points.map(&.kind).should eq(["backup", "snapshot"])
  end

  it "uses the location's midnight, not utc's" do
    zone = Time::Location.fixed("minus6", -6 * 3600)
    stamp = at("2026-12-08 03:00")
    Presenter.day_label(stamp, NOW, UTC_ZONE).should eq("Today")
    Presenter.day_label(stamp, NOW, zone).should eq("Yesterday")
    Presenter.when_label(stamp, NOW, zone).should eq("yesterday 21:00")
    Presenter.when_label(at("2026-12-06 01:20"), NOW, UTC_ZONE).should eq("Dec 6 01:20")
    Presenter.time_label(at("2026-12-06 01:05"), UTC_ZONE).should eq("01:05")
  end

  it "filters by kind and only shows the newest ones until asked for more" do
    backups = (1..25).map { |index| item(stored(index.to_i64, at("2026-11-01 01:00") + index * 3600)) }
    rows = [row("hd-1", at("2026-12-01 01:00")), row("hd-2", at("2026-12-02 01:00"))]
    all = Presenter.listing(backups, rows, nil, false, NOW, UTC_ZONE)
    all.show.should eq("all")
    all.visible.size.should eq(20)
    all.older.should eq(7)
    only_backups = Presenter.listing(backups, rows, "backups", false, NOW, UTC_ZONE)
    only_backups.visible.size.should eq(20)
    only_backups.older.should eq(5)
    only_backups.days.flat_map(&.points).select { |point| only_backups.visible?(point) }.all?(&.backup?).should be_true
    only_snapshots = Presenter.listing(backups, rows, "snapshots", false, NOW, UTC_ZONE)
    only_snapshots.visible.size.should eq(2)
    only_snapshots.older.should eq(0)
    only_snapshots.days.count { |day| only_snapshots.day_visible?(day) }.should eq(2)
    expanded = Presenter.listing(backups, rows, "all", true, NOW, UTC_ZONE)
    expanded.visible.size.should eq(27)
    expanded.older.should eq(0)
  end

  it "falls back to all for a filter it doesn't know" do
    Presenter.show_filter("nonsense").should eq("all")
    Presenter.show_filter(nil).should eq("all")
    Presenter.show_filter(" Snapshots ").should eq("snapshots")
  end

  it "builds paths that keep the filter, the selected backup and the older switch" do
    listing = Presenter.listing([item(stored(1_i64, at("2026-12-08 01:00")))], [] of Hotdish::Web::Presenters::SnapshotsPresenter::Row, "backups", true, NOW, UTC_ZONE)
    listing.path("/vms/web01/protect").should eq("/vms/web01/protect?show=backups&older=1")
    listing.path("/vms/web01/protect", show: "all", expanded: false).should eq("/vms/web01/protect")
    listing.path("/vms/web01/protect", restore: 4_i64, expanded: false).should eq("/vms/web01/protect?show=backups&restore=4")
  end

  it "says how old a backup is" do
    Presenter.age_text(20).should eq("under a minute")
    Presenter.age_text(31 * 60).should eq("31 min")
    Presenter.age_text(8 * 3600 + 40 * 60).should eq("8 h 40 min")
    Presenter.age_text(3 * 3600).should eq("3 h")
    Presenter.age_text(2 * 86_400 + 4 * 3600).should eq("2 d 4 h")
    Presenter.age_text(-5).should eq("under a minute")
  end

  it "says when a settled weekly or monthly backup stops being kept, and why an unlisted full copy is still there" do
    schedule = Hotdish::Backups::Schedule.default(1_i64).copy_with(keep_daily: 7, keep_weekly: 4, keep_monthly: 3, max_age_days: nil)
    today = Time.unix(at("2026-12-08 09:00"))
    dec1 = at("2026-12-01 01:00")
    nov2 = at("2026-11-02 01:00")
    buckets = {1_i64 => ["newest", "daily", "weekly"], 2_i64 => ["daily"], 3_i64 => ["weekly"], 4_i64 => ["weekly", "monthly"]}
    Presenter.keep_note(item(stored(1_i64, at("2026-12-08 01:00"))), buckets, schedule, today, UTC_ZONE).should be_nil
    Presenter.keep_note(item(stored(2_i64, at("2026-12-07 01:00"))), buckets, schedule, today, UTC_ZONE).should be_nil
    Presenter.keep_note(item(stored(3_i64, dec1)), buckets, schedule, today, UTC_ZONE).should eq("weekly, kept until Dec 29")
    Presenter.keep_note(item(stored(4_i64, nov2)), buckets, schedule, today, UTC_ZONE).should eq("monthly, kept until Feb 2, 2027")
    Presenter.keep_note(item(stored(4_i64, nov2)), buckets, schedule.copy_with(max_age_days: 60), today, UTC_ZONE).should eq("monthly, kept until Jan 1, 2027")
    needed = Presenter::ChainInfo.new(true, 0, 1_i64, 2, false, nil)
    Presenter.keep_note(item(stored(9_i64, 1_i64), needed), buckets, schedule, today, UTC_ZONE).should eq("kept because later backups build on it")
    Presenter.keep_note(item(stored(9_i64, 1_i64)), buckets, schedule, today, UTC_ZONE).should be_nil
    Presenter.keep_note(item(stored(3_i64, dec1, "failed")), buckets, schedule, today, UTC_ZONE).should be_nil
  end

  it "finds scheduled runs that succeeded on a retry and the failed tries they replace" do
    failed = stored(1_i64, at("2026-12-06 01:00"), "failed").copy_with(error: "Upload timed out after 30 min")
    retried = stored(2_i64, at("2026-12-06 01:20"))
    lonely = stored(3_i64, at("2026-12-04 01:00"), "failed").copy_with(error: "disk busy")
    later = stored(4_i64, at("2026-12-04 09:00"))
    two = stored(5_i64, at("2026-12-02 01:00"), "failed")
    three = stored(6_i64, at("2026-12-02 01:30"), "failed")
    fixed = stored(7_i64, at("2026-12-02 02:00"))
    notes, hidden = Presenter.retry_notes([failed, retried, lonely, later, two, three, fixed].map { |backup| item(backup) }, UTC_ZONE)
    notes[2_i64].should eq("second try, the 01:00 run timed out")
    notes[7_i64].should eq("third try, the 01:00 run failed")
    notes.has_key?(4_i64).should be_false
    hidden.should eq(Set{1_i64, 5_i64, 6_i64})
  end

  it "builds the buckets for a tab from its schedule and succeeded backups" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    first = RouteSupport.good_backup(vm_id)
    second = RouteSupport.good_backup(vm_id)
    vm = Hotdish::VMs::Repo.find_by_name!("web01")
    tab = Presenter.tab(vm, 50)
    tab.succeeded_count.should eq(2)
    tab.buckets.keys.to_set.should eq(Set{first, second}.select { |id| tab.buckets.has_key?(id) }.to_set)
    tab.buckets[second].should contain("newest")
  end

  it "writes the strip text for keeping, schedule and drills" do
    schedule = Hotdish::Backups::Schedule.default(1_i64)
    Presenter.keeping_text(schedule).should eq("7 daily, 4 weekly")
    Presenter.keeping_text(schedule.copy_with(keep_weekly: 0, keep_monthly: 3, max_age_days: 30)).should eq("7 daily, 3 monthly, nothing older than 30 days")
    Presenter.keeping_text(schedule.copy_with(keep_daily: 0, keep_weekly: 0, keep_monthly: 0)).should eq("Newest only")
    Presenter.timing_short(schedule).should eq("Every day at 03:00")
    Presenter.drill_summary(nil).should eq({"secondary", "Never"})
    drill = Hotdish::Backups::Drill.new(1_i64, 1_i64, 1_i64, "succeeded", nil, 52_000_i64, nil, at("2026-11-21 04:00"), at("2026-11-21 04:01"))
    kind, text = Presenter.drill_summary(drill)
    kind.should eq("success")
    text.should end_with("booted in 52 s")
    Presenter.drill_summary(drill.copy_with(status: "failed")).should eq({"danger", Time.unix(drill.started_at).to_local.to_s("%b %-d") + ", failed"})
  end

  it "describes a snapshot by description or name, who took it, how big it is and where it lives" do
    Presenter.snapshot_text(row("hd-1", 1_i64, description: "before php"), "josh", "pv-01").should eq({"before php", "by josh, 2.8 GB on pv-01"})
    Presenter.snapshot_text(row("hd-1", 1_i64, description: "before php")).should eq({"before php", "by hand, 2.8 GB"})
    Presenter.snapshot_text(row("hd-2", 1_i64, automatic: true), "system", "pv-01").should eq({"hd-2", "automatic, 2.8 GB on pv-01"})
  end
end

describe "restore estimate" do
  it "falls back to the assumed rate and says it is a guess when the host has no history" do
    RouteSupport.setup
    estimate = Presenter.restore_estimate(1_i64, 7_500_000_000_i64)
    estimate.measured?.should be_false
    estimate.samples.should eq(0)
    estimate.low.should eq(300_i64)
    estimate.high.should eq(900_i64)
    estimate.text.should eq("about 5 to 15 min")
    Presenter.estimate_sentence(7_500_000_000_i64, "local", estimate).should contain("That's a guess")
    Presenter.estimate_sentence(7_500_000_000_i64, "local", estimate).should start_with("Downloads 7 GB and rebuilds the disk, about 5 to 15 min on local.")
  end

  it "uses the median throughput of the host's last restores and drills" do
    RouteSupport.setup
    restore_job(1_i64, "restore", "succeeded", 1_500_000_000_i64, 60_i64)
    restore_job(1_i64, "drill", "succeeded", 3_000_000_000_i64, 60_i64)
    restore_job(1_i64, "restore", "succeeded", 600_000_000_i64, 60_i64)
    estimate = Presenter.restore_estimate(1_i64, 7_500_000_000_i64)
    estimate.measured?.should be_true
    estimate.samples.should eq(3)
    estimate.low.should eq(240_i64)
    estimate.high.should eq(450_i64)
    estimate.text.should eq("about 4 to 8 min")
    Presenter.estimate_sentence(7_500_000_000_i64, "local", estimate).should end_with("Based on the last 3 restores on it.")
  end

  it "ignores other hosts, failed jobs, other kinds and jobs with nothing recorded" do
    RouteSupport.setup
    rack = BackupSpecSupport.add_host("rack")
    restore_job(1_i64, "restore", "succeeded", 1_500_000_000_i64, 60_i64)
    restore_job(rack, "restore", "succeeded", 100_000_000_i64, 60_i64)
    restore_job(1_i64, "restore", "failed", 1_000_000_i64, 60_i64)
    restore_job(1_i64, "backup", "succeeded", 1_000_000_i64, 60_i64)
    restore_job(1_i64, "restore", "succeeded", 0_i64, 60_i64)
    Presenter.host_rate(1_i64).samples.should eq(1)
    Presenter.host_rate(1_i64).per_second.should eq(25_000_000.0)
    Presenter.host_rate(rack).per_second.should eq(100_000_000.0 / 60)
    Presenter.host_rate(rack + 1).measured?.should be_false
  end

  it "only looks at the last ten and takes the middle of an even count" do
    RouteSupport.setup
    2.times { |index| restore_job(1_i64, "restore", "succeeded", 60_000_000_i64, 60_i64, 1_700_000_000_i64 + index) }
    5.times { |index| restore_job(1_i64, "restore", "succeeded", 1_200_000_000_i64, 60_i64, 1_800_000_000_i64 + index) }
    5.times { |index| restore_job(1_i64, "restore", "succeeded", 3_000_000_000_i64, 60_i64, 1_800_000_100_i64 + index) }
    rate = Presenter.host_rate(1_i64)
    rate.samples.should eq(10)
    rate.per_second.should eq((20_000_000.0 + 50_000_000.0) / 2)
  end

  it "shows small downloads as a minute and large ones in hours" do
    Presenter::Estimate.new(5_i64, 20_i64, 0).text.should eq("about 1 min")
    Presenter::Estimate.new(120_i64, 130_i64, 0).text.should eq("about 2 to 3 min")
    Presenter::Estimate.new(300_i64, 300_i64, 2).text.should eq("about 5 min")
    Presenter::Estimate.new(7_000_i64, 12_000_i64, 2).text.should eq("about 2 to 3 h")
    Presenter::Estimate.new(7_200_i64, 7_300_i64, 2).text.should eq("about 2 h")
  end

  it "answers over the api for a host" do
    RouteSupport.setup
    restore_job(1_i64, "restore", "succeeded", 1_500_000_000_i64, 60_i64)
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("GET", "/api/v1/backups/#{backup_id}/restore-estimate?host=1")
    reply.status.should eq(200)
    reply.json["host_id"].as_i64.should eq(1_i64)
    reply.json["measured"].as_bool.should be_true
    reply.json["samples"].as_i.should eq(1)
    reply.json["text"].as_s.should eq("about 1 min")
    RouteSupport.call("GET", "/api/v1/backups/#{backup_id}/restore-estimate?host=ghost").status.should eq(422)
    RouteSupport.call("GET", "/api/v1/backups/999/restore-estimate").status.should eq(404)
  end
end

describe "restore target" do
  it "keeps the offline and closed hosts in the list but out of the estimates and the default" do
    hosts = [Presenter::HostChoice.new(1_i64, "local", "offline"), Presenter::HostChoice.new(2_i64, "rack"), Presenter::HostChoice.new(3_i64, "spare", "closed to new VMs")]
    backup = stored(5_i64, NOW.to_unix - 8 * 3600 - 40 * 60 - 30)
    target = Presenter.restore_target(backup, nil, hosts, NO_RATES, NOW, 3_i64)
    target.host_id.should eq(2_i64)
    target.estimates.keys.should eq([2_i64])
    target.age.should eq("8 h 40 min")
    target.when_label.should eq(Presenter.when_label(backup.started_at, NOW))
    target.bytes.should eq(1_048_576_i64)
    hosts[0].available?.should be_false
    hosts[1].available?.should be_true
  end

  it "prefers the host the backup came from, then the fallback" do
    hosts = [Presenter::HostChoice.new(1_i64, "local"), Presenter::HostChoice.new(2_i64, "rack")]
    backup = stored(5_i64, 1_i64).copy_with(host_id: 2_i64)
    Presenter.restore_target(backup, nil, hosts, NO_RATES, NOW).host_id.should eq(2_i64)
    Presenter.restore_target(backup.copy_with(host_id: 9_i64), nil, hosts, NO_RATES, NOW, 2_i64).host_id.should eq(2_i64)
    Presenter.restore_target(backup.copy_with(host_id: 9_i64), nil, hosts, NO_RATES, NOW).host_id.should eq(1_i64)
  end

  it "downloads the whole chain" do
    chain = Presenter::ChainInfo.new(false, 1, 5_000_000_i64, 0, false, 100_i64)
    target = Presenter.restore_target(stored(5_i64, 1_i64), chain, [Presenter::HostChoice.new(1_i64, "local")], NO_RATES, NOW)
    target.bytes.should eq(5_000_000_i64)
  end
end

private def flash_text(reply : RouteSupport::Reply) : String
  cookie = (reply.headers.get?("Set-Cookie") || [] of String).find(&.starts_with?("hotdish_flash=")) || return ""
  URI.decode_www_form(cookie.lchop("hotdish_flash=").split(';').first)
end

private def delete_vm(name : String) : Nil
  Hotdish.db.writer.exec("DELETE FROM vms WHERE name = ?", name)
end

describe "backups of deleted vms" do
  it "groups them by name with count, bytes and the newest first" do
    RouteSupport.setup
    one = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"), "web01")
    two = RouteSupport.good_backup(Hotdish::VMs::Repo.find_by_name!("web01").id, "web01")
    other = RouteSupport.good_backup(BackupSpecSupport.add_vm("db01"), "db01")
    kept = RouteSupport.good_backup(BackupSpecSupport.add_vm("api01"), "api01")
    Hotdish.db.writer.exec("UPDATE backups SET started_at = 1000 WHERE id = ?", one)
    Hotdish.db.writer.exec("UPDATE backups SET started_at = 2000 WHERE id = ?", two)
    Hotdish.db.writer.exec("UPDATE backups SET started_at = 3000 WHERE id = ?", other)
    delete_vm("web01")
    delete_vm("db01")
    groups = Presenter.deleted_groups
    groups.map(&.vm_name).should eq(["db01", "web01"])
    groups[1].count.should eq(2)
    groups[1].bytes.should eq(20_i64)
    groups[1].newest_at.should eq(2000_i64)
    groups[1].restore_id.should eq(two)
    groups.flat_map(&.items).compact_map(&.backup).map(&.id).should_not contain(kept)
  end

  it "skips backups that failed, the panel database and pruned ones" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    good = RouteSupport.good_backup(vm_id)
    gone = RouteSupport.good_backup(vm_id)
    Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE id = ?", gone)
    broken = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-x")
    Hotdish::Backups::Store.fail_backup(broken, "failed", "boom")
    delete_vm("web01")
    Presenter.deleted_groups.flat_map(&.items).compact_map(&.backup).map(&.id).should eq([good])
  end

  it "lists them on the backups page with a way to restore and delete each one" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = RouteSupport.good_backup(vm_id)
    delete_vm("web01")
    body = RouteSupport.call("GET", "/backups").body
    body.should contain("From deleted VMs")
    body.should contain(%(data-deleted-vm="web01"))
    body.should contain(%(href="/backups/#{backup_id}/restore">Restore as new</a>))
    body.should contain(%(data-backup-action="/backups/#{backup_id}/delete"))
    body.should contain(%(id="backup-delete-modal"))
    body.should contain(%(name="return" value="/backups"))
  end

  it "hides the section when there are none" do
    RouteSupport.setup
    RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    body = RouteSupport.call("GET", "/backups").body
    body.should_not contain("From deleted VMs")
    body.should_not contain("backup-delete-modal")
  end

  it "doesn't offer a restore when the chain is broken, and holds back delete while later ones need it" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    full = RouteSupport.good_backup(vm_id)
    chained = RouteSupport.good_backup(vm_id)
    Hotdish.db.writer.exec("UPDATE backups SET incremental = 1, parent_id = ? WHERE id = ?", full, chained)
    delete_vm("web01")
    body = RouteSupport.call("GET", "/backups").body
    body.should contain(%(data-backup-action="/backups/#{chained}/delete"))
    body.should contain(%(disabled title="Later backups build on this one. Delete those first.">Delete))
    Presenter.deleted_groups.first.restore_id.should eq(chained)
  end

  it "shows the restore panel on its own page, without the over option" do
    RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    delete_vm("web01")
    reply = RouteSupport.call("GET", "/backups/#{backup_id}/restore")
    reply.status.should eq(200)
    reply.body.should contain(%(action="/backups/#{backup_id}/restore"))
    reply.body.should contain(%(<input type="hidden" name="mode" value="new">))
    reply.body.should contain("The VM this came from is deleted, so this makes a new one.")
    reply.body.should contain(%(name="return" value="/backups/#{backup_id}/restore"))
    reply.body.should contain(%(value="web01-restored"))
    reply.body.should_not contain("restore_mode_in_place")
    reply.body.should_not contain("data-restore-close")
    reply.body.should_not contain(%(class="card d-none"))
  end

  it "sends a backup of a live vm to its protect tab with the panel open" do
    RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("GET", "/backups/#{backup_id}/restore")
    reply.status.should eq(302)
    reply.headers["Location"].should eq("/vms/web01/protect?restore=#{backup_id}#restore")
  end

  it "is not found for backups that can't be restored" do
    RouteSupport.setup
    id = Hotdish::Backups::Store.insert_backup(1_i64, BackupSpecSupport.add_vm("web01"), "web01", "manual", "pending-x")
    RouteSupport.call("GET", "/backups/#{id}/restore").status.should eq(404)
    RouteSupport.call("GET", "/backups/999/restore").status.should eq(404)
  end

  it "restores a deleted vm's backup as a new vm from the panel's form" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    delete_vm("web01")
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web01-restored&host_id=1&address_mode=auto&return=/backups/#{backup_id}/restore")
    reply.headers["Location"].should eq("/vms/web01-restored")
    BackupSpecSupport.wait_idle
    host.restores.first.target_vm_name.should eq("web01-restored")
  end
end

describe "restore panel form" do
  it "ignores the host and address the form sends along when restoring over the vm" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=web01&name=web01-restored&host_id=1&address_mode=auto&address=&return=/vms/web01/protect")
    reply.headers["Location"].should match(/\A\/jobs\/\d+\z/)
    BackupSpecSupport.wait_idle
    host.restores.size.should eq(1)
  end

  it "still asks for the typed name before restoring over the vm" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=&host_id=1&return=/vms/web01/protect")
    reply.headers["Location"].should eq("/vms/web01/protect")
    flash_text(reply).should contain("type web01 to confirm")
    host.restores.should be_empty
  end
end
