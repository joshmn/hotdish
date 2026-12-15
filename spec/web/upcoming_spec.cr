require "./support/http"

private NOW = Time.local(2026, 12, 1, 10, 0, 0)

private def configure_s3 : Nil
  Hotdish::Settings.set("s3.bucket", "bkt")
  Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
  Hotdish::Settings.set_secret("s3.access_key", "AK")
  Hotdish::Settings.set_secret("s3.secret_key", "SK")
end

private def old_vm(name : String) : Hotdish::VMs::VM
  vm = WebHttp.vm(name)
  Hotdish.db.writer.exec("UPDATE vms SET created_at = 1000 WHERE id = ?", vm.id)
  Hotdish::VMs::Repo.find!(vm.id)
end

private def good_backup(vm : Hotdish::VMs::VM, at : Time) : Int64
  Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, ?, 'scheduled', ?, 'succeeded', ?, ?)",
    vm.id, vm.name, "hotdish/#{vm.name}/#{at.to_unix}/", at.to_unix, at.to_unix + 60).last_insert_id
end

private def drill_at(vm : Hotdish::VMs::VM, at : Time) : Nil
  Hotdish.db.writer.exec("INSERT INTO backup_schedules (vm_id, drill_interval_days) VALUES (?, 30) ON CONFLICT (vm_id) DO UPDATE SET drill_interval_days = 30", vm.id)
  Hotdish.db.writer.exec("INSERT INTO drills (vm_id, status, started_at, finished_at) VALUES (?, 'passed', ?, ?)", vm.id, at.to_unix, at.to_unix + 60)
end

private def summary(items : Array(Hotdish::Web::Presenters::Upcoming::Item)) : Array({String, String, String})
  items.map { |item| {item.at.to_s("%b %-d %H:%M"), item.kind, item.vm_name} }
end

describe Hotdish::Web::Presenters::Upcoming do
  before_each do
    WebHttp.setup
  end

  it "lists the next backup in each vm's slot and leaves out vms that won't run" do
    configure_s3
    web01 = old_vm("web01")
    good_backup(web01, Time.local(2026, 12, 1, 3, 5, 0))
    web02 = old_vm("web02")
    good_backup(web02, Time.local(2026, 12, 1, 3, 5, 0))
    Hotdish::Backups::Schedules.update(web02.id, "daily", 22, 0, 7, 4, 0, Hotdish::Audit::Actor.system)
    off = old_vm("off01")
    Hotdish::Backups::Schedules.update(off.id, "off", 3, 0, 7, 4, 0, Hotdish::Audit::Actor.system)
    old_vm("new01").tap { |vm| Hotdish.db.writer.exec("UPDATE vms SET status = 'provisioning' WHERE id = ?", vm.id) }
    items = Hotdish::Web::Presenters::Upcoming.items(NOW).select { |item| item.kind == "backup" }
    summary(items).should eq([{"Dec 1 22:00", "backup", "web02"}, {"Dec 2 03:00", "backup", "web01"}])
    items.first.host_name.should eq("local")
  end

  it "says a missed backup is due now and when a failed one tries again" do
    configure_s3
    missed = old_vm("web01")
    failed = old_vm("web02")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web02', 'scheduled', 'x', 'failed', ?, ?)", failed.id, NOW.to_unix - 600, NOW.to_unix - 300)
    items = Hotdish::Web::Presenters::Upcoming.items(NOW).select { |item| item.kind == "backup" }
    now_item = items.find { |item| item.vm_id == missed.id && item.at == NOW }.not_nil!
    now_item.note.should eq("Due now, starts within a minute")
    retry = items.find { |item| item.vm_id == failed.id && item.note == "Tries again after a failed backup" }.not_nil!
    retry.at.should eq(Time.unix(NOW.to_unix - 300 + 1800).in(NOW.location))
  end

  it "skips backups and drills when s3 isn't set up" do
    vm = old_vm("web01")
    good_backup(vm, Time.local(2026, 12, 1, 3, 5, 0))
    Hotdish::Web::Presenters::Upcoming.items(NOW).select { |item| item.kind.in?("backup", "drill") }.should be_empty
  end

  it "places a restore drill when it's due and moves it out of the backup window" do
    configure_s3
    soon = old_vm("web01")
    good_backup(soon, Time.local(2026, 12, 1, 3, 5, 0))
    drill_at(soon, Time.local(2026, 12, 1, 16, 0, 0).shift(days: -30))
    night = old_vm("web02")
    good_backup(night, Time.local(2026, 12, 1, 3, 5, 0))
    drill_at(night, Time.local(2026, 12, 2, 2, 30, 0).shift(days: -30))
    later = old_vm("web03")
    good_backup(later, Time.local(2026, 12, 1, 3, 5, 0))
    drill_at(later, NOW.shift(days: -10))
    never = old_vm("web04")
    drills = Hotdish::Web::Presenters::Upcoming.items(NOW).select { |item| item.kind == "drill" }
    summary(drills).should eq([{"Dec 1 16:00", "drill", "web01"}, {"Dec 2 06:00", "drill", "web02"}])
    drills.none? { |item| item.vm_id == never.id }.should be_true
  end

  it "lists automatic snapshots from the same schedule the snapshot scheduler uses" do
    Hotdish::Settings.set("snapshot.frequency", "hourly")
    Hotdish::Settings.set("snapshot.minute", "15")
    vm = old_vm("web01")
    Hotdish.db.writer.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, status) VALUES (?, ?, ?, 'succeeded')", vm.id, Time.local(2026, 12, 1, 9, 15, 0).to_unix, Time.local(2026, 12, 1, 9, 15, 0).to_unix)
    items = Hotdish::Web::Presenters::Upcoming.items(NOW).select { |item| item.kind == "snapshot" }
    items.size.should eq(24)
    items.first.at.should eq(Time.local(2026, 12, 1, 10, 15, 0))
    items.last.at.should eq(Time.local(2026, 12, 2, 9, 15, 0))
    items.first.note.should eq("Only if the VM is running")
    Hotdish::Web::Presenters::Upcoming.grouped?(items).should be_true
    Hotdish::Web::Presenters::Upcoming.hour_label(items.first.at, NOW).should eq("Today, 10 AM")
    Hotdish::Web::Presenters::Upcoming.time_label(items.last.at, NOW).should eq("Tomorrow, 9:15 AM")
  end

  it "says tomorrow on the day the clocks go forward" do
    chicago = Time::Location.load("America/Chicago")
    now = Time.local(2026, 3, 8, 12, 0, 0, location: chicago)
    Hotdish::Web::Presenters::Upcoming.hour_label(Time.local(2026, 3, 9, 9, 0, 0, location: chicago), now).should eq("Tomorrow, 9 AM")
    Hotdish::Web::Presenters::Upcoming.hour_label(Time.local(2026, 3, 8, 18, 0, 0, location: chicago), now).should eq("Today, 6 PM")
  end

  it "shows the upcoming tab with plain times in the panel's local time" do
    configure_s3
    vm = old_vm("web01")
    good_backup(vm, Time.local.at_beginning_of_day)
    browser = WebBrowser.session
    page = browser.get("/jobs/upcoming")
    page.status.should eq(200)
    body = page.body
    body.should contain("Times are the panel's local time")
    body.should contain(%(href="/jobs/upcoming" aria-current="page"))
    body.should contain("Backup")
    body.should contain(%(href="/vms/web01"))
    browser.get("/jobs").body.should contain(%(href="/jobs/upcoming"))
  end

  it "says when nothing is coming up" do
    WebBrowser.session.get("/jobs/upcoming").body.should contain("No backups, drills, snapshots or restarts are scheduled in the next 24 hours.")
  end
end
