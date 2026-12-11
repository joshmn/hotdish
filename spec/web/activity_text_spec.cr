require "./support/all"
require "../../src/hotdish/web/controllers/hosts_controller"

private def add_vm(name : String = "web01") : Hotdish::VMs::VM
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 4096, 40, 'ready')", name, "52:54:00:#{Random::Secure.hex(3).scan(/../).map(&.[0]).join(":")}")
  Hotdish::VMs::Repo.find_by_name!(name)
end

private def job(id : Int64, kind : String, status : String, created : Int64, started : Int64? = nil, finished : Int64? = nil, error : String? = nil, params : String = "{}", vm_id : Int64? = 1_i64) : Hotdish::Jobs::Job
  Hotdish::Jobs::Job.new(id, 1_i64, vm_id, "web01", kind, status, nil, nil, nil, nil, nil, nil, params, error, "", "schedule", created, started, finished)
end

private def backup(vm : Hotdish::VMs::VM, job_id : Int64?, kind : String, status : String, started : Int64, size : Int64? = nil) : Nil
  if job_id
    Hotdish.db.writer.exec("INSERT OR IGNORE INTO jobs (id, host_id, kind, status, actor) VALUES (?, 1, 'backup', ?, 'schedule')", job_id, status)
  end
  Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, job_id, started_at, finished_at) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?)", vm.id, vm.name, kind, "p#{Random::Secure.hex(3)}/", status, size, job_id, started, started + 60)
end

describe Hotdish::Web::Presenters::ActivityText do
  it "keeps the first sentence of an error, in sentence case and short" do
    Hotdish::Web::Presenters::ActivityText.reason("upload to S3 timed out after 3 tries. retrying later").should eq("Upload to S3 timed out after 3 tries")
    Hotdish::Web::Presenters::ActivityText.reason("x" * 90).should eq("X" + "x" * 59 + "...")
    Hotdish::Web::Presenters::ActivityText.reason("  ").should be_nil
    Hotdish::Web::Presenters::ActivityText.reason(nil).should be_nil
    Hotdish::Web::Presenters::ActivityText.reason("...").should be_nil
  end

  it "says how long something took in words" do
    Hotdish::Web::Presenters::ActivityText.took(45_i64).should eq("45 s")
    Hotdish::Web::Presenters::ActivityText.took(180_i64).should eq("3 min")
    Hotdish::Web::Presenters::ActivityText.took(3900_i64).should eq("1 h 5 min")
    Hotdish::Web::Presenters::ActivityText.took(7200_i64).should eq("2 h")
  end

  it "describes finished, retried and failed backups and snapshots" do
    vm = add_vm
    base = 1_700_000_000_i64
    backup(vm, 11_i64, "scheduled", "succeeded", base, 1_503_238_554_i64)
    backup(vm, 12_i64, "scheduled", "failed", base + 1000)
    backup(vm, nil, "scheduled", "succeeded", base + 2200)
    backup(vm, 13_i64, "manual", "failed", base + 5000)
    facts = Hotdish::Web::Presenters::ActivityText.backup_facts([11_i64, 12_i64, 13_i64])
    facts.keys.sort.should eq([11_i64, 12_i64, 13_i64])
    Hotdish::Web::Presenters::ActivityText.job_text(job(11_i64, "backup", "succeeded", base, base, base + 180, vm_id: vm.id), facts[11_i64]).should eq("Backup finished, 1.4 GB in 3 min")
    clock = Time.unix(base + 2200).to_local.to_s("%H:%M")
    Hotdish::Web::Presenters::ActivityText.job_text(job(12_i64, "backup", "failed", base + 1000, error: "boom", vm_id: vm.id), facts[12_i64]).should eq("Backup failed, retried at #{clock} and worked")
    Hotdish::Web::Presenters::ActivityText.job_text(job(13_i64, "backup", "failed", base + 5000, error: "the bucket answered 403 Forbidden. try again", vm_id: vm.id), facts[13_i64]).should eq("Backup failed: The bucket answered 403 Forbidden")
    Hotdish::Web::Presenters::ActivityText.job_text(job(14_i64, "snapshot.create", "succeeded", base, params: %({"snapshot":"before-upgrade"}))).should eq("Snapshot before-upgrade")
    Hotdish::Web::Presenters::ActivityText.job_text(job(15_i64, "vm.resize", "failed", base, error: "not enough memory on the host")).should eq("Resizing VM failed: Not enough memory on the host")
    Hotdish::Web::Presenters::ActivityText.job_text(job(16_i64, "vm.resize", "succeeded", base)).should eq("Resizing VM")
  end

  it "doesn't call a failure retried when the next good backup came too late" do
    vm = add_vm
    backup(vm, 21_i64, "scheduled", "failed", 1_000_000_i64)
    backup(vm, nil, "scheduled", "succeeded", 1_000_000_i64 + 7 * 3600)
    facts = Hotdish::Web::Presenters::ActivityText.backup_facts([21_i64])
    Hotdish::Web::Presenters::ActivityText.job_text(job(21_i64, "backup", "failed", 1_000_000_i64, error: "timed out", vm_id: vm.id), facts[21_i64]).should eq("Backup failed: Timed out")
  end
end

describe "dashboard activity batches" do
  it "folds scheduled backups that started together into one entry and keeps manual ones single" do
    vm = add_vm
    base = 1_700_000_000_i64
    backup(vm, 31_i64, "scheduled", "succeeded", base, 1_000_000_000_i64)
    backup(vm, 32_i64, "scheduled", "succeeded", base + 30, 500_000_000_i64)
    backup(vm, 33_i64, "scheduled", "failed", base + 90)
    backup(vm, 34_i64, "manual", "succeeded", base + 100, 10_i64)
    jobs = [
      job(35_i64, "vm.resize", "succeeded", base + 400),
      job(34_i64, "backup", "succeeded", base + 100),
      job(33_i64, "backup", "failed", base + 90),
      job(32_i64, "backup", "succeeded", base + 30),
      job(31_i64, "backup", "succeeded", base),
    ]
    entries = Hotdish::Web::Presenters::DashboardPresenter.activity_entries(jobs)
    entries.size.should eq(3)
    entries[0].job.id.should eq(35_i64)
    entries[1].job.id.should eq(34_i64)
    entries[1].batch.should be_nil
    batch = entries[2].batch.not_nil!
    entries[2].at.should eq(base)
    {batch.count, batch.done, batch.failed, batch.running}.should eq({3, 2, 1, 0})
    Hotdish::Web::Presenters::DashboardPresenter.batch_parts(batch).should eq([{"2 done", false}, {"1 failed", true}, {"1.4 GB sent", false}])
    html = WebSpec.render_dashboard([WebSpec.host], [] of Hotdish::Web::Presenters::VmRow, entries: entries)
    html.should contain(%(<a href="/backups">Backups, 3 VMs</a>))
    html.should contain(%(2 done, <span class="text-danger-emphasis">1 failed</span>, 1.4 GB sent))
  end

  it "stops at the entry limit" do
    jobs = (1..20).map { |index| job(index.to_i64, "vm.resize", "succeeded", 1_700_000_000_i64 - index) }
    Hotdish::Web::Presenters::DashboardPresenter.activity_entries(jobs, 5).size.should eq(5)
  end
end

describe "dashboard host check-in warning" do
  it "warns about a quiet host before the offline alert would fire" do
    row = Hotdish::Web::Presenters::HostInventory::Row.new(2_i64, "pv-03", "remote", "offline", Hotdish::VERSION, "amd64", Time.utc.to_unix - 60, 0_i64, 6_i64, false, false, false, "")
    item = Hotdish::Web::Presenters::DashboardPresenter.host_items(row).first
    item.kind.should eq("warning")
    item.title.should eq("pv-03 hasn't checked in for 1 minute")
    item.detail.should eq("Its 6 VMs may still be fine. Hot Dish raises an alert if it's still quiet after 2 minutes.")
    late = row.copy_with(last_seen_at: Time.utc.to_unix - 600)
    Hotdish::Web::Presenters::DashboardPresenter.host_items(late).first.kind.should eq("danger")
  end
end
