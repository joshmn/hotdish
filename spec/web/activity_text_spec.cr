require "./support/all"
require "../../src/hotdish/web/routes/hosts"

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

describe Hotdish::Web::ActivityText do
  it "keeps the first sentence of an error, in sentence case and short" do
    Hotdish::Web::ActivityText.reason("upload to S3 timed out after 3 tries. retrying later").should eq("Upload to S3 timed out after 3 tries")
    Hotdish::Web::ActivityText.reason("x" * 90).should eq("X" + "x" * 59 + "...")
    Hotdish::Web::ActivityText.reason("  ").should be_nil
    Hotdish::Web::ActivityText.reason(nil).should be_nil
  end

  it "says how long something took in words" do
    Hotdish::Web::ActivityText.took(45_i64).should eq("45 s")
    Hotdish::Web::ActivityText.took(180_i64).should eq("3 min")
    Hotdish::Web::ActivityText.took(3900_i64).should eq("1 h 5 min")
    Hotdish::Web::ActivityText.took(7200_i64).should eq("2 h")
  end

  it "describes finished, retried and failed backups and snapshots" do
    vm = add_vm
    base = 1_700_000_000_i64
    backup(vm, 11_i64, "scheduled", "succeeded", base, 1_503_238_554_i64)
    backup(vm, 12_i64, "scheduled", "failed", base + 1000)
    backup(vm, nil, "scheduled", "succeeded", base + 2200)
    backup(vm, 13_i64, "manual", "failed", base + 5000)
    facts = Hotdish::Web::ActivityText.backup_facts([11_i64, 12_i64, 13_i64])
    facts.keys.sort.should eq([11_i64, 12_i64, 13_i64])
    Hotdish::Web::ActivityText.job_text(job(11_i64, "backup", "succeeded", base, base, base + 180, vm_id: vm.id), facts[11_i64]).should eq("Backup finished, 1.4 GB in 3 min")
    clock = Time.unix(base + 2200).to_local.to_s("%H:%M")
    Hotdish::Web::ActivityText.job_text(job(12_i64, "backup", "failed", base + 1000, error: "boom", vm_id: vm.id), facts[12_i64]).should eq("Backup failed, retried at #{clock} and worked")
    Hotdish::Web::ActivityText.job_text(job(13_i64, "backup", "failed", base + 5000, error: "the bucket answered 403 Forbidden. try again", vm_id: vm.id), facts[13_i64]).should eq("Backup failed: The bucket answered 403 Forbidden")
    Hotdish::Web::ActivityText.job_text(job(14_i64, "snapshot.create", "succeeded", base, params: %({"snapshot":"before-upgrade"}))).should eq("Snapshot before-upgrade")
    Hotdish::Web::ActivityText.job_text(job(15_i64, "vm.resize", "failed", base, error: "not enough memory on the host")).should eq("Resizing VM failed: Not enough memory on the host")
    Hotdish::Web::ActivityText.job_text(job(16_i64, "vm.resize", "succeeded", base)).should eq("Resizing VM")
  end

  it "doesn't call a failure retried when the next good backup came too late" do
    vm = add_vm
    backup(vm, 21_i64, "scheduled", "failed", 1_000_000_i64)
    backup(vm, nil, "scheduled", "succeeded", 1_000_000_i64 + 7 * 3600)
    facts = Hotdish::Web::ActivityText.backup_facts([21_i64])
    Hotdish::Web::ActivityText.job_text(job(21_i64, "backup", "failed", 1_000_000_i64, error: "timed out", vm_id: vm.id), facts[21_i64]).should eq("Backup failed: Timed out")
  end
end

