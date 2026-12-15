require "./support/all"
require "../../src/hotdish/web/controllers/hosts_controller"

private alias Attention = Hotdish::Web::Presenters::DashboardPresenter::Attention

private def host_row(name : String = "rack", status : String = "online", version : String? = Hotdish::VERSION, hardening : Bool = false, id : Int64 = 2_i64, last_seen : Int64? = nil) : Hotdish::Web::Presenters::HostInventory::Row
  Hotdish::Web::Presenters::HostInventory::Row.new(id, name, "remote", status, version, "amd64", last_seen, 0_i64, 0_i64, false, false, false, "", needs_hardening: hardening)
end

private def add_vm(name : String = "web01") : Hotdish::VMs::VM
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 4096, 40, 'ready')", name, "52:54:00:#{Random::Secure.hex(3).scan(/../).map(&.[0]).join(":")}")
  Hotdish::VMs::Repo.find_by_name!(name)
end

private def rows_for(vms : Array(Hotdish::VMs::VM)) : Array(Hotdish::Web::Presenters::VmRow)
  vms.map { |vm| WebSpec.row(vm) }
end

private def titles(items : Array(Attention)) : Array(String)
  items.map(&.title)
end

private def attention(hosts : Array(Hotdish::Web::Presenters::HostInventory::Row) = [] of Hotdish::Web::Presenters::HostInventory::Row, alerts : Array(Hotdish::Web::Presenters::AlertRow) = [] of Hotdish::Web::Presenters::AlertRow, vms : Array(Hotdish::Web::Presenters::VmRow) = [] of Hotdish::Web::Presenters::VmRow) : Array(Attention)
  Hotdish::Web::Presenters::DashboardPresenter.attention(hosts, alerts, vms)
end

describe Hotdish::Web::Presenters::DashboardPresenter do
  before_each do
    Hotdish::Settings.set("backup.age_key_confirmed", "true")
  end

  it "has nothing to say when everything is fine" do
    attention([host_row]).should be_empty
  end

  it "turns firing alerts into danger items that link to monitoring" do
    alert = Hotdish::Web::Presenters::AlertRow.new(1_i64, "host_disk", "host:1", "Disk is at 91%", Time.utc.to_unix - 3600, true)
    item = attention(alerts: [alert]).first
    item.kind.should eq("danger")
    item.title.should eq("Disk is at 91%")
    item.detail.should contain("1 h ago")
    item.detail.should contain("Acknowledged")
    item.href.should eq("/monitoring")
  end

  it "flags offline hosts, old agents and hosts that aren't hardened, and skips the local host" do
    offline = host_row("pv1", "offline", last_seen: Time.utc.to_unix - 240)
    old = host_row("pv2", version: "0.1.0", hardening: true, id: 3_i64)
    local = Hotdish::Web::Presenters::HostInventory::Row.new(1_i64, "local", "local", "offline", nil, nil, nil, 0_i64, 0_i64, false, false, false, "", needs_hardening: true)
    items = attention([local, offline, old])
    titles(items).should eq([
      "pv1 hasn't checked in for 4 minutes",
      "pv2 is on agent 0.1.0, the panel is on #{Hotdish::VERSION}",
      "pv2 isn't hardened",
    ])
    items.first.kind.should eq("danger")
    items.first.detail.should eq("It has no VMs. The numbers here are the last ones it sent.")
    items[1].href.should eq("/hosts/3/agent")
    items[2].href.should eq("/hosts/3/security")
  end

  it "flags a VM whose last backup failed, but not one that succeeded after" do
    Hotdish::Settings.set("s3.bucket", "bkt")
    Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    bad = add_vm("db01")
    good = add_vm("web01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'db01', 'scheduled', 'z/', 'succeeded', ?, ?)", bad.id, Time.utc.to_unix - 2 * 86400, Time.utc.to_unix - 2 * 86400)
    Hotdish.db.writer.exec("INSERT INTO jobs (id, host_id, kind, status, actor) VALUES (41, 1, 'backup', 'failed', 'schedule')")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, error, job_id, started_at, finished_at) VALUES (1, ?, 'db01', 'scheduled', 'a/', 'failed', 'S3 refused the upload with a 403', 41, ?, ?)", bad.id, Time.utc.to_unix - 60, Time.utc.to_unix - 50)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, error, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'b/', 'failed', 'oops', 100, 110)", good.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'c/', 'succeeded', 200, 210)", good.id)
    items = attention(vms: rows_for([bad, good]))
    titles(items).should eq(["Backup of db01 failed"])
    items.first.detail.should eq("S3 refused the upload with a 403. The last good backup is 2 days old.")
    items.first.href.should eq("/jobs/41")
    items.first.action.should eq("See the log")
  end

  it "says so when VMs exist but S3 isn't set up" do
    vm = add_vm
    titles(attention(vms: rows_for([vm]))).should eq(["S3 isn't set up, so nothing is being backed up"])
    attention.should be_empty
  end

  it "counts jobs waiting for a slot per host" do
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    2.times { Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (1, 'backup', 'waiting', 'josh')") }
    item = attention.first
    item.kind.should eq("secondary")
    item.title.should eq("2 jobs are waiting for a free slot on local")
    item.detail.should eq("Each host runs 1 heavy job at a time.")
    item.href.should eq("/jobs?status=waiting&host=1")
  end

  it "orders items by severity and leaves the backup key to the banner" do
    Hotdish::Settings.set("backup.age_key_confirmed", "false")
    alert = Hotdish::Web::Presenters::AlertRow.new(1_i64, "x", "host:1", "Disk is at 91%", Time.utc.to_unix, false)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (1, 'backup', 'waiting', 'josh')")
    items = attention(alerts: [alert])
    items.map(&.kind).should eq(["danger", "secondary"])
    items.map(&.href).should_not contain("/backups/key")
  end

  it "colors bars by how full they are" do
    Hotdish::Web::Presenters::DashboardPresenter.bar_class(nil).should eq("progress-bar")
    Hotdish::Web::Presenters::DashboardPresenter.bar_class(69.9).should eq("progress-bar")
    Hotdish::Web::Presenters::DashboardPresenter.bar_class(70.0).should eq("progress-bar bg-warning")
    Hotdish::Web::Presenters::DashboardPresenter.bar_class(90.0).should eq("progress-bar bg-danger")
  end

  it "sums what each host has handed out to VMs" do
    add_vm("a")
    add_vm("b")
    allocated = Hotdish::Web::Presenters::DashboardPresenter.allocated
    allocated[1_i64].vcpus.should eq(4)
    allocated[1_i64].ram_mb.should eq(8192)
  end

  it "says when a failed backup has no log and no good backup before it" do
    Hotdish::Settings.set("s3.bucket", "bkt")
    Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    vm = add_vm("db01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'db01', 'scheduled', 'a/', 'failed', ?, ?)", vm.id, Time.utc.to_unix - 3600, Time.utc.to_unix - 3600)
    item = attention(vms: rows_for([vm])).first
    item.detail.should eq("It failed 1 h ago. There's no good backup yet.")
    item.href.should eq("/backups/vms/db01")
    item.action.should eq("Open backups")
  end

  it "warns when a host's storage is nearly full" do
    gib = 1024_i64 * 1024 * 1024
    cap = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1000_i64 * gib, 140_i64 * gib, 0_i64, 16384_i64, 0_i64, 8, 0, 100_i64 * gib)
    room = Hotdish::Web::Presenters::CapacityPresenter.build(2_i64, cap, 0_i64, nil, Hotdish::VMs::Capacity::Pending.new(0, 0_i64, 0_i64), 9, true, Hotdish::Web::Presenters::CapacityPresenter.preset)
    item = Hotdish::Web::Presenters::DashboardPresenter.attention([host_row("pv2")], [] of Hotdish::Web::Presenters::AlertRow, [] of Hotdish::Web::Presenters::VmRow, {2_i64 => room}).first
    item.kind.should eq("warning")
    item.title.should eq("pv2 storage is 86% full")
    item.detail.should start_with("140 GB free.")
    item.href.should eq("/hosts/2")
  end

  it "describes each job in the activity list" do
    base = WebSpec.job(1_i64, "succeeded").copy_with(actor: "josh", started_at: 100_i64, finished_at: 292_i64)
    Hotdish::Web::Presenters::DashboardPresenter.activity_line(base).text.should eq("Done in 3 min 12 s, by josh")
    failed = Hotdish::Web::Presenters::DashboardPresenter.activity_line(base.copy_with(status: "failed", error: "403 Forbidden from the bucket"))
    failed.text.should eq("Failed: 403 Forbidden from the bucket.")
    failed.failed.should be_true
    running = base.copy_with(status: "running", kind: "backup", percent: 40.0)
    Hotdish::Web::Presenters::DashboardPresenter.activity_line(running).text.should eq("Running, 40% done, by josh")
    Hotdish::Web::Presenters::DashboardPresenter.activity_line(base.copy_with(status: "waiting")).text.should eq("Waiting for a free slot, by josh")
  end

  it "counts setup steps on the dashboard the way the VM list does" do
    vm = add_vm("new01")
    Hotdish.db.writer.exec("UPDATE vms SET status = 'provisioning' WHERE id = ?", vm.id)
    Hotdish.db.writer.exec("INSERT INTO jobs (id, host_id, vm_id, vm_name, kind, status, actor) VALUES (41, 1, ?, 'new01', 'vm.create', 'running', 'josh')", vm.id)
    Hotdish.db.writer.exec("INSERT INTO job_phases (job_id, phase, at) VALUES (41, 'preparing disk', 100), (41, 'waiting for guest agent', 110)")
    job = Hotdish::Jobs.find(41_i64).not_nil!
    listed = Hotdish::Web::Presenters::SetupSteps.progress_for(vm, "ubuntu-24.04").not_nil!
    Hotdish::Web::Presenters::DashboardPresenter.activity(job).text.should eq("Running, #{listed}, by josh")
  end
end

describe "storage fill estimate" do
  it "estimates days left from a week of growth" do
    day = 86400_i64
    gib = 1024.0 * 1024 * 1024
    presenter = Hotdish::Web::Presenters::DashboardPresenter
    presenter.fill_days_between({0_i64, 100 * gib}, {day * 7, 170 * gib}, (90 * gib).to_i64).should eq(9)
    presenter.fill_days_between({0_i64, 100 * gib}, {day, 170 * gib}, (90 * gib).to_i64).should be_nil
    presenter.fill_days_between({0_i64, 170 * gib}, {day * 7, 100 * gib}, (90 * gib).to_i64).should be_nil
    presenter.fill_days_between({0_i64, 100 * gib}, {day * 7, 100.001 * gib}, (900 * gib).to_i64).should be_nil
    presenter.fill_days_between(nil, nil, 1_i64).should be_nil
  end
end
