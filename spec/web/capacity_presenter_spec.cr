require "./support/all"
require "../../src/hotdish/web/presenters/capacity_presenter"

private GIB = 1024_i64 * 1024 * 1024

private def capacity(vcpus : Int32 = 0, ram_mb : Int64 = 0_i64, disk_virtual : Int64 = 0_i64, cpus : Int32 = 8, total_mb : Int64 = 32768_i64, disk_total : Int64 = 1000_i64 * GIB, disk_free : Int64 = 800_i64 * GIB) : Hotdish::HostTypes::Capacity
  Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", disk_total, disk_free, disk_virtual, total_mb, ram_mb, cpus, vcpus, 100_i64 * GIB)
end

private def none_pending : Hotdish::VMs::Capacity::Pending
  Hotdish::VMs::Capacity::Pending.new(0, 0_i64, 0_i64)
end

private def room(cap : Hotdish::HostTypes::Capacity, pending = none_pending, free_ipv4 : Int32 = 50, stats : Hotdish::HostTypes::HostStats? = nil) : Hotdish::Web::Presenters::CapacityPresenter::HostRoom
  Hotdish::Web::Presenters::CapacityPresenter.build(1_i64, cap, 1_700_000_000_i64, stats, pending, free_ipv4, true, Hotdish::Web::Presenters::CapacityPresenter.preset)
end

describe Hotdish::Web::Presenters::CapacityPresenter do
  it "reads the medium preset from the size presets" do
    preset = Hotdish::Web::Presenters::CapacityPresenter.preset
    {preset.vcpus, preset.ram_mb, preset.disk_gb}.should eq({2, 4096_i64, 40_i64})
  end

  it "counts how many medium VMs fit and names what runs out first" do
    found = room(capacity(ram_mb: 16384_i64))
    found.fits.should eq(3)
    found.limited_by.should eq("memory")
  end

  it "stops at the free IPv4 addresses" do
    found = room(capacity, free_ipv4: 2)
    found.fits.should eq(2)
    found.limited_by.should eq("IPv4 addresses")
  end

  it "adds VMs that are still being set up to what is given out" do
    found = room(capacity(vcpus: 4, ram_mb: 4096_i64), Hotdish::VMs::Capacity::Pending.new(2, 4096_i64, 40_i64))
    found.vcpus.given.should eq(6)
    found.ram_mb.given.should eq(8192)
    found.disk_bytes.given.should eq(40_i64 * GIB)
  end

  it "says zero when the host is already past a limit" do
    found = room(capacity(vcpus: 40))
    found.fits.should eq(0)
    found.vcpus.over_limit?.should be_true
    found.vcpus.given_percent.should eq(100.0)
  end

  it "reports what is in use from the latest stats" do
    found = room(capacity, stats: WebSpec.host_stats)
    found.vcpus.used.should eq(3)
    found.ram_mb.used.should eq(8192)
    found.disk_bytes.used.should eq(200_i64 * GIB)
  end

  it "reads from the sampled cache" do
    Hotdish::Monitoring.store.store_capacity(1_i64, capacity, Time.utc.to_unix)
    Hotdish::Web::Presenters::CapacityPresenter.for_host(1_i64).should_not be_nil
    Hotdish::Web::Presenters::CapacityPresenter.for_host(2_i64).should be_nil
  end

  it "describes the ratios in use" do
    Hotdish::Web::Presenters::CapacityPresenter.ratios_text.should eq("CPU at 4:1, memory at 1x with 2 GB kept for the host, disk at 1.5x with 10% kept free")
  end
end

describe "job phase history" do
  it "keeps one row per phase change and ignores repeated progress" do
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor) VALUES (1, 'vm.create', 'josh')").last_insert_id.as(Int64)
    reporter = Hotdish::Jobs::DatabaseReporter.new(job_id)
    reporter.phase("preparing disk")
    reporter.progress("preparing disk", 50.0)
    reporter.phase("waiting for guest agent")
    reporter.phase("preparing disk")
    Hotdish::Jobs.phases(job_id).map(&.phase).should eq(["preparing disk", "waiting for guest agent", "preparing disk"])
  end
end

describe "vm state timestamps" do
  it "moves state_changed_at only when the status changes" do
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status, state_changed_at) VALUES (1, 'web01', '52:54:00:00:00:09', 1, 2, 4096, 40, 'ready', 5)")
    vm = Hotdish::VMs::Repo.find_by_name!("web01")
    Hotdish::VMs::Repo.set_status(vm.id, "ready")
    Hotdish::VMs::Repo.state_changed_at(vm.id).should eq(5)
    Hotdish::VMs::Repo.set_status(vm.id, "failed")
    (Hotdish::VMs::Repo.state_changed_at(vm.id) || 0).should be > 5
  end

  it "only reports an up or down change after the first sample" do
    store = Hotdish::Monitoring::Store.new
    store.observe_vm(1_i64, "web01", true, 10_i64).should be_false
    store.observe_vm(1_i64, "web01", true, 20_i64).should be_false
    store.observe_vm(1_i64, "web01", false, 30_i64).should be_true
  end
end

describe Hotdish::Backups::Backup do
  it "counts extra disks in its total size" do
    manifest = {disks: [{size_bytes: 300}, {size_bytes: 200}]}.to_json
    backup = Hotdish::Backups::Backup.new(1_i64, 1_i64, nil, "web01", "manual", "p", "succeeded", 1000_i64, nil, nil, manifest, nil, nil, 0_i64, nil)
    backup.total_bytes.should eq(1500)
    backup.copy_with(manifest: "not json").total_bytes.should eq(1000)
    backup.copy_with(manifest: nil, size_bytes: nil).total_bytes.should eq(0)
  end
end

describe "room bars against the limit" do
  it "measures what's given against what the ratios allow, and busy against the hardware" do
    measure = Hotdish::Web::Presenters::CapacityPresenter::Measure.new(12_i64, 7_i64, 8_i64, 32_i64)
    measure.given_percent.should eq(37.5)
    measure.over_limit?.should be_false
    measure.busy?.should be_false
    Hotdish::Web::Presenters::CapacityPresenter::Measure.new(12_i64, 8_i64, 8_i64, 32_i64).busy?.should be_true
  end
end
