require "./support/all"
require "../../src/hotdish/web/routes/hosts"

private alias Attention = Hotdish::Web::DashboardPresenter::Attention

private def host_row(name : String = "rack", status : String = "online", version : String? = Hotdish::VERSION, hardening : Bool = false, id : Int64 = 2_i64, last_seen : Int64? = nil) : Hotdish::Web::Routes::Hosts::Row
  Hotdish::Web::Routes::Hosts::Row.new(id, name, "remote", status, version, "amd64", last_seen, 0_i64, 0_i64, false, false, false, "", needs_hardening: hardening)
end

private def add_vm(name : String = "web01") : Hotdish::VMs::VM
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 4096, 40, 'ready')", name, "52:54:00:#{Random::Secure.hex(3).scan(/../).map(&.[0]).join(":")}")
  Hotdish::VMs::Repo.find_by_name!(name)
end

private def rows_for(vms : Array(Hotdish::VMs::VM)) : Array(Hotdish::Web::VmRow)
  vms.map { |vm| WebSpec.row(vm) }
end

private def titles(items : Array(Attention)) : Array(String)
  items.map(&.title)
end

private def attention(hosts : Array(Hotdish::Web::Routes::Hosts::Row) = [] of Hotdish::Web::Routes::Hosts::Row, alerts : Array(Hotdish::Web::AlertRow) = [] of Hotdish::Web::AlertRow, vms : Array(Hotdish::Web::VmRow) = [] of Hotdish::Web::VmRow) : Array(Attention)
  Hotdish::Web::DashboardPresenter.attention(hosts, alerts, vms)
end

describe Hotdish::Web::DashboardPresenter do
  before_each do
    Hotdish::Settings.set("backup.age_key_confirmed", "true")
  end

  it "has nothing to say when everything is fine" do
    attention([host_row]).should be_empty
  end

  it "turns firing alerts into danger items that link to monitoring" do
    alert = Hotdish::Web::AlertRow.new(1_i64, "host_disk", "host:1", "Disk is at 91%", Time.utc.to_unix - 3600, true)
    item = attention(alerts: [alert]).first
    item.kind.should eq("danger")
    item.title.should eq("Disk is at 91%")
    item.detail.should contain("1h ago")
    item.detail.should contain("Acknowledged")
    item.href.should eq("/monitoring")
  end

  it "flags offline hosts, old agents and hosts that aren't hardened, and skips the local host" do
    offline = host_row("pv1", "offline", last_seen: Time.utc.to_unix - 240)
    old = host_row("pv2", version: "0.1.0", hardening: true, id: 3_i64)
    local = Hotdish::Web::Routes::Hosts::Row.new(1_i64, "local", "local", "offline", nil, nil, nil, 0_i64, 0_i64, false, false, false, "", needs_hardening: true)
    items = attention([local, offline, old])
    titles(items).should eq([
      "pv1 is offline",
      "pv2 is on agent 0.1.0, the panel is on #{Hotdish::VERSION}",
      "pv2 isn't hardened",
    ])
    items.first.kind.should eq("danger")
    items.first.detail.should contain("4m ago")
    items[1].href.should eq("/hosts/3?tab=agent")
    items[2].href.should eq("/hosts/3?tab=security")
  end

  it "flags a VM whose last backup failed, but not one that succeeded after" do
    Hotdish::Settings.set("s3.bucket", "bkt")
    Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    bad = add_vm("db01")
    good = add_vm("web01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, error, started_at, finished_at) VALUES (1, ?, 'db01', 'scheduled', 'a/', 'failed', 'S3 refused the upload with a 403', 100, 110)", bad.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, error, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'b/', 'failed', 'oops', 100, 110)", good.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'c/', 'succeeded', 200, 210)", good.id)
    items = attention(vms: rows_for([bad, good]))
    titles(items).should eq(["db01 failed its last backup"])
    items.first.detail.should contain("S3 refused the upload with a 403.")
    items.first.href.should eq("/backups/vms/db01")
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

  it "asks for the backup key until it is saved, and orders items by severity" do
    Hotdish::Settings.set("backup.age_key_confirmed", "false")
    alert = Hotdish::Web::AlertRow.new(1_i64, "x", "host:1", "Disk is at 91%", Time.utc.to_unix, false)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (1, 'backup', 'waiting', 'josh')")
    items = attention(alerts: [alert])
    items.map(&.kind).should eq(["danger", "warning", "secondary"])
    items[1].href.should eq("/backups/key")
  end

  it "colors bars by how full they are" do
    Hotdish::Web::DashboardPresenter.bar_class(nil).should eq("progress-bar")
    Hotdish::Web::DashboardPresenter.bar_class(69.9).should eq("progress-bar")
    Hotdish::Web::DashboardPresenter.bar_class(70.0).should eq("progress-bar bg-warning")
    Hotdish::Web::DashboardPresenter.bar_class(90.0).should eq("progress-bar bg-danger")
  end

  it "sums what each host has handed out to VMs" do
    add_vm("a")
    add_vm("b")
    allocated = Hotdish::Web::DashboardPresenter.allocated
    allocated[1_i64].vcpus.should eq(4)
    allocated[1_i64].ram_mb.should eq(8192)
  end
end
