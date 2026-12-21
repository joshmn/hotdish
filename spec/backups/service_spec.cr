require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"

private def setup_env(host : BackupSpecSupport::StubHost = BackupSpecSupport::StubHost.new(1_i64, "local")) : BackupSpecSupport::StubHost
  BackupSpecSupport.reset
  Hotdish::Hosts.register(host)
  BackupSpecSupport.configure_s3
  host
end

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "127.0.0.1")
end

private def make_backup(vm_id : Int64, name : String = "web01") : Int64
  manifest = %({"version":1,"hotdish_version":"x","vm_name":"#{name}","created_at":"2026-01-01T00:00:00Z","ip":"10.0.0.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{"vcpus":"4","ram_mb":"4096","disk_gb":"40"}})
  id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, name, "manual", "pending-#{Random::Secure.hex(4)}")
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", "hotdish/#{name}/20260101T000000Z-#{id}/", manifest, "0" * 64, id)
  id
end

describe Hotdish::Backups::Service do
  describe "backup_now" do
    it "creates a running row, runs the host backup and marks it succeeded" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      vm = Hotdish::VMs::Repo.find?(vm_id).not_nil!
      Hotdish::Monitoring::Alerts.fire("backup_failed", "vm:web01", "the last backup failed", 1_i64)
      job_id = Hotdish::Backups::Service.backup_now(vm, actor)
      BackupSpecSupport.wait_idle
      host.backups.size.should eq(1)
      request = host.backups.first
      request.vm_name.should eq("web01")
      request.age_recipient.should eq(BackupSpecSupport::AGE_RECIPIENT)
      request.object_prefix.should match(/\Ahotdish\/web01\/\d{8}T\d{6}Z-\d+\/\z/)
      request.manifest_extra["image"].should eq("ubuntu-24.04")
      request.manifest_extra["script"].should eq("baseline")
      request.manifest_extra["vcpus"].should eq("2")
      backups = Hotdish::Backups::Service.list(vm_id)
      backups.size.should eq(1)
      backups.first.status.should eq("succeeded")
      backups.first.kind.should eq("manual")
      backups.first.size_bytes.should eq(1000)
      backups.first.sha256.should eq("ab" * 32)
      backups.first.job_id.should eq(job_id)
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      subject = Hotdish::Jobs.find(job_id).not_nil!.subject
      subject.type.should eq("backup")
      subject.id.should eq(backups.first.id)
      subject.label.should match(/\Aweb01 backup \d{8}T\d{6}Z\z/)
      BackupSpecSupport.resolved?("backup_failed", "vm:web01").should be_true
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.start'", as: Int64).should eq(1)
    end

    it "marks the row failed and fires an alert when the host raises" do
      host = setup_env
      host.backup_error = Hotdish::Backups::Error.new("zstd failed")
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      job_id = Hotdish::Backups::Service.backup_now(vm, actor)
      BackupSpecSupport.wait_idle
      backup = Hotdish::Backups::Service.list(vm.id).first
      backup.status.should eq("failed")
      backup.error.should eq("zstd failed")
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
      alerts = BackupSpecSupport.fired("backup_failed")
      alerts.size.should eq(1)
      alerts.first.subject.should eq("vm:web01")
      alerts.first.message.should contain("zstd failed")
    end

    it "marks cancelled backups cancelled and does not alert" do
      host = setup_env
      host.backup_delay = 300.milliseconds
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      job_id = Hotdish::Backups::Service.backup_now(vm, actor)
      sleep 50.milliseconds
      Hotdish::Backups::Service.cancel(job_id, actor).should be_true
      BackupSpecSupport.wait_idle
      Hotdish::Backups::Service.list(vm.id).first.status.should eq("cancelled")
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("cancelled")
      BackupSpecSupport.fired("backup_failed").should be_empty
    end

    it "refuses without s3" do
      BackupSpecSupport.reset
      Hotdish::Hosts.register(BackupSpecSupport::StubHost.new(1_i64, "local"))
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      expect_raises(Hotdish::Backups::Unavailable, /no backup destination is set up/) { Hotdish::Backups::Service.backup_now(vm, actor) }
    end

    it "refuses when the host is offline" do
      host = setup_env
      host.online = false
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      expect_raises(Hotdish::Backups::Unavailable, /offline/) { Hotdish::Backups::Service.backup_now(vm, actor) }
    end

    it "checks scratch capacity against the allocated disk size" do
      host = setup_env
      host.capacity_value = host.capacity_value.copy_with(scratch_free_bytes: 1_i64 * 1024 * 1024 * 1024)
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      expect_raises(Hotdish::Backups::CapacityError, "not enough scratch space: needs 20.0 GB, only 1.0 GB free") { Hotdish::Backups::Service.backup_now(vm, actor) }
      Hotdish::Backups::Service.list(vm.id).should be_empty
    end

    it "records a failed row and alerts when a scheduled backup is refused" do
      host = setup_env
      host.capacity_value = host.capacity_value.copy_with(scratch_free_bytes: 0_i64)
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      expect_raises(Hotdish::Backups::CapacityError) { Hotdish::Backups::Service.backup_now(vm, Hotdish::Audit::Actor.system, "scheduled") }
      rows = Hotdish::Backups::Service.list(vm.id)
      rows.size.should eq(1)
      rows.first.status.should eq("failed")
      rows.first.error.should eq("not enough scratch space: needs 20.0 GB, only 0.0 GB free")
      BackupSpecSupport.fired("backup_failed").size.should eq(1)
    end

    it "refuses a second backup while one is running" do
      host = setup_env
      host.backup_delay = 300.milliseconds
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      Hotdish::Backups::Service.backup_now(vm, actor)
      expect_raises(Hotdish::Backups::Error, /already has a backup running/) { Hotdish::Backups::Service.backup_now(vm, actor) }
      BackupSpecSupport.wait_idle
    end

    it "runs only as many backups at once per host as the heavy job limit allows" do
      host = setup_env
      Hotdish::Settings.set("jobs.heavy_per_host", "1")
      host.backup_delay = 150.milliseconds
      first = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      second = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web02")).not_nil!
      Hotdish::Backups::Service.backup_now(first, actor)
      waiting = Hotdish::Backups::Service.backup_now(second, actor)
      sleep 60.milliseconds
      host.backups.size.should eq(1)
      Hotdish::Jobs.find(waiting).not_nil!.status.should eq("waiting")
      BackupSpecSupport.wait_idle
      host.backups.size.should eq(2)
      Hotdish::Jobs.find(waiting).not_nil!.status.should eq("succeeded")
    end

    it "prunes old backups after a success" do
      fake = FakeS3.new
      host = setup_env
      BackupSpecSupport.configure_s3(fake.endpoint)
      vm_id = BackupSpecSupport.add_vm("web01")
      Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(vm_id, "daily", 3, 0, 2, 0, 30))
      3.times do |index|
        prefix = "hotdish/web01/2026010#{index + 1}T030000Z-#{index + 100}/"
        id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", prefix)
        Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', started_at = ?, finished_at = ? WHERE id = ?", Time.utc(2026, 1, index + 1, 3).to_unix, Time.utc(2026, 1, index + 1, 3).to_unix, id)
        fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes[1, 2, 3]
        fake.objects["#{prefix}domain.xml"] = Bytes[1]
        fake.objects["#{prefix}manifest.json"] = Bytes[1]
      end
      vm = Hotdish::VMs::Repo.find?(vm_id).not_nil!
      Hotdish::Backups::Service.backup_now(vm, actor)
      BackupSpecSupport.wait_idle
      statuses = Hotdish::Backups::Store.backups_for(vm_id, include_pruned: true).map(&.status)
      statuses.count("pruned").should eq(2)
      statuses.count("succeeded").should eq(2)
      fake.objects.keys.none?(&.starts_with?("hotdish/web01/20260101")).should be_true
      fake.objects.keys.none?(&.starts_with?("hotdish/web01/20260102")).should be_true
      fake.objects.keys.any?(&.starts_with?("hotdish/web01/20260103")).should be_true
      fake.close
    end
  end

  describe "restore" do
    it "restores in place for an unprotected vm" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01", locked: false)
      backup_id = make_backup(vm_id)
      job_id = Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.mode.should eq(Hotdish::HostTypes::RestoreMode::InPlace)
      request.target_vm_name.should eq("web01")
      request.source_vm_name.should eq("web01")
      request.object_prefix.should eq("hotdish/web01/20260101T000000Z-#{backup_id}/")
      request.age_identity.should eq(Hotdish::Keys.age_identity)
      request.network.should be_nil
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    end

    it "refuses in place restores of protected vms" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01", locked: true)
      backup_id = make_backup(vm_id)
      expect_raises(Hotdish::Backups::ProtectedError, /protected/) { Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor) }
    end

    it "refuses to restore a backup that did not succeed" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "hotdish/web01/20260101T000000Z-1/")
      expect_raises(Hotdish::Backups::Error, /only successful VM backups can be restored/) { Hotdish::Backups::Service.restore(id, "new", nil, "web02", actor) }
      expect_raises(Hotdish::Backups::NotFound) { Hotdish::Backups::Service.restore(9999_i64, "new", nil, "web02", actor) }
    end

    it "restores as a new vm with a new ip, mac and row" do
      host = setup_env
      Hotdish::Settings.set("host.bridge", "br7")
      Hotdish::Settings.set_secret("tailscale.auth_key", "tskey-secret")
      vm_id = BackupSpecSupport.add_vm("web01", locked: true)
      backup_id = make_backup(vm_id)
      job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", actor)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.mode.should eq(Hotdish::HostTypes::RestoreMode::AsNew)
      request.target_vm_name.should eq("web01-copy")
      request.source_vm_name.should eq("web01")
      network = request.network.not_nil!
      network.address.should eq("192.168.10.2")
      network.prefix.should eq(24)
      network.gateway.should eq("192.168.10.1")
      network.bridge.should eq("br7")
      network.mac.should match(/\A52:54:00:[0-9a-f]{2}:[0-9a-f]{2}:[0-9a-f]{2}\z/)
      original_mac = Hotdish.db.reader.query_one("SELECT mac FROM vms WHERE name = 'web01'", as: String)
      network.mac.should_not eq(original_mac)
      row = Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!
      row.status.should eq("ready")
      row.uuid.should eq("uuid-web01-copy")
      row.protected.should be_true
      row.mac.should eq(network.mac)
      row.username.should_not be_empty
      BackupSpecSupport.address_state("192.168.10.2").should eq({"used", row.id})
      host.written.should eq([{"/root/.hotdish-ts-key", "tskey-secret", 0o600}])
      host.execs.first.should eq(["tailscale", "up", "--auth-key=file:/root/.hotdish-ts-key", "--hostname=web01-copy"])
      host.execs.last.should eq(["rm", "-f", "/root/.hotdish-ts-key"])
      host.execs.flatten.join(" ").should_not contain("tskey-secret")
      Hotdish::Jobs.find(job_id).not_nil!.log.should_not contain("tskey-secret")
    end

    it "marks the new vm failed when the restore fails" do
      host = setup_env
      host.restore_error = Hotdish::Backups::Error.new("checksum mismatch")
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      job_id = Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01-copy", actor)
      BackupSpecSupport.wait_idle
      Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.status.should eq("failed")
      BackupSpecSupport.held_addresses.select { |(_, state, _)| state == "used" }.should be_empty
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    end

    it "restores a backup whose vm was deleted, taking sizes from the manifest" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
      Hotdish::Backups::Service.restore(backup_id, "new", nil, "web09", actor)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.vcpus.should eq(4)
      request.ram_mb.should eq(4096)
      Hotdish.db.reader.query_one("SELECT disk_gb FROM vms WHERE name = 'web09'", as: Int64).should eq(40)
      expect_raises(Hotdish::Backups::NotFound, /no longer exists/) { Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor) }
    end

    it "validates names" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      ["", "  ", "Bad Name", "-lead", "a_b", "x" * 64, "9lives", "1"].each do |name|
        expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Service.restore(backup_id, "new", nil, name, actor) }
      end
      expect_raises(Hotdish::Backups::ValidationError, /already exists/) { Hotdish::Backups::Service.restore(backup_id, "new", nil, "web01", actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Service.restore(backup_id, "new", nil, nil, actor) }
    end

    it "accepts exactly the names vm create accepts" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      expect_raises(Hotdish::Backups::ValidationError, Hotdish::VMs::Names::RULES) { Hotdish::Backups::Service.restore(backup_id, "new", nil, "9lives", actor) }
      Hotdish::Backups::Service::NAME_PATTERN.should eq(Hotdish::VMs::Names::PATTERN)
      ["9lives", "web-01", "a", "a" + "b" * 62, "a" + "b" * 63, "trail-", "-lead", "UPPER"].each do |name|
        Hotdish::Backups::Service.valid_name?(name).should eq(name.matches?(Hotdish::VMs::Names::PATTERN))
      end
      long = "a" + "b" * 62
      Hotdish::Backups::Service.restore(backup_id, "new", nil, long, actor)
      BackupSpecSupport.wait_idle
      Hotdish::VMs::Repo.find_by_name?(long).should_not be_nil
    end

    it "releases the vm row when the pool is empty" do
      setup_env
      Hotdish.db.writer.exec("UPDATE ips SET state = 'excluded' WHERE state = 'free'")
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      expect_raises(Hotdish::VMs::PoolEmptyError) { Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", actor) }
      Hotdish::VMs::Repo.find_by_name?("web02").should be_nil
    end

    it "refuses when capacity is short" do
      host = setup_env
      host.capacity_value = host.capacity_value.copy_with(memory_total_mb: 1024_i64)
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      expect_raises(Hotdish::Backups::CapacityError, /not enough RAM/) { Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", actor) }
    end

    it "refuses to restore as new onto a host that isn't taking new VMs, but still restores in place" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01", locked: false)
      backup_id = make_backup(vm_id)
      Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
      expect_raises(Hotdish::Backups::ValidationError, "local isn't taking new VMs. Turn on Accept new VMs on its Settings tab to use it.") do
        Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", actor)
      end
      expect_raises(Hotdish::Backups::ValidationError, /local isn't taking new VMs/) do
        Hotdish::Backups::Service.restore(backup_id, "new", nil, "web02", actor, 1_i64)
      end
      Hotdish::VMs::Repo.find_by_name?("web02").should be_nil
      host.restores.should be_empty
      Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor)
      BackupSpecSupport.wait_idle
      host.restores.first.mode.should eq(Hotdish::HostTypes::RestoreMode::InPlace)
    end
  end

  describe "drills" do
    it "reserves a waiting drill's trimmed resources and extra disks until the drill finishes" do
      host = setup_env
      Hotdish::Settings.set("jobs.heavy_per_host", "1")
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      Hotdish.db.writer.exec("UPDATE vms SET vcpus = 8, ram_mb = 8192 WHERE id = ?", vm_id)
      disk = Hotdish::Backups::Manifest::DiskEntry.new("data", "vdb", "data.age", 40_i64, "0" * 64, 3_i64 * Hotdish::VMs::Capacity::GIB, 80_i64)
      Hotdish.db.writer.exec("UPDATE backups SET manifest = json_set(manifest, '$.disks', json_array(json(?))) WHERE id = ?", disk.to_json, backup_id)
      held = SpecSupport.hold_slots(host.id)
      begin
        job_id = Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find!(vm_id)).not_nil!
        Hotdish::Jobs.find(job_id).not_nil!.status.should eq("waiting")
        Hotdish::VMs::Capacity.pending(host.id).should eq(Hotdish::VMs::Capacity::Pending.new(2, 2048_i64, 23_i64))
        Hotdish::VMs::Capacity.pending(2_i64).vcpus.should eq(0)
        limit = Hotdish::VMs::Capacity.ram_limit_mb(host.capacity)
        Hotdish::VMs::Capacity.check(host, 1, limit - 1024, 1_i64).first.should contain("RAM")
      ensure
        SpecSupport.free_slots(held)
        BackupSpecSupport.wait_idle
      end
      Hotdish::VMs::Capacity.pending(host.id).ram_mb.should eq(0)
    end

    it "counts the drill only once after it appears in the host's capacity" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      host.after_restore = ->(request : Hotdish::HostTypes::RestoreRequest) do
        host.domains << host.domain(request.target_vm_name).not_nil!
        host.capacity_value = host.capacity_value.copy_with(memory_allocated_mb: request.ram_mb.to_i64)
        available = Hotdish::VMs::Capacity.ram_limit_mb(host.capacity) - request.ram_mb
        Hotdish::VMs::Capacity.check(host, 1, available, 1_i64).should be_empty
        Hotdish::VMs::Capacity.check(host, 1, available + 1, 1_i64).first.should contain("RAM")
        nil
      end
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find!(vm_id)).should_not be_nil
      BackupSpecSupport.wait_idle
      Hotdish::Backups::Service.drills(vm_id).first.status.should eq("passed")
    end

    it "still runs on a host that isn't taking new VMs" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!).should_not be_nil
      BackupSpecSupport.wait_idle
      host.restores.first.mode.should eq(Hotdish::HostTypes::RestoreMode::Drill)
      Hotdish::Backups::Service.drills(vm_id).first.status.should eq("passed")
    end

    it "runs a drill with trimmed resources, records a pass and resolves alerts" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      vm = Hotdish::VMs::Repo.find?(vm_id).not_nil!
      Hotdish::Monitoring::Alerts.fire("drill_failed", "vm:web01", "the last drill failed", 1_i64)
      Hotdish::Backups::Service.run_drill(vm).should_not be_nil
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.mode.should eq(Hotdish::HostTypes::RestoreMode::Drill)
      request.target_vm_name.should match(/\Adrill-web01-\d{8}\z/)
      request.vcpus.should eq(2)
      request.ram_mb.should eq(2048)
      request.network.should be_nil
      drill = Hotdish::Backups::Service.drills(vm_id).first
      drill.status.should eq("passed")
      BackupSpecSupport.resolved?("drill_failed").should be_true
    end

    it "records a failure and fires drill_failed" do
      host = setup_env
      host.restore_error = Hotdish::Backups::Error.new("guest agent didn't answer")
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!)
      BackupSpecSupport.wait_idle
      Hotdish::Backups::Service.drills(vm_id).first.status.should eq("failed")
      BackupSpecSupport.fired("drill_failed").size.should eq(1)
    end

    it "removes the drill vm when the host lost track of it" do
      host = setup_env
      host.after_restore = ->(request : Hotdish::HostTypes::RestoreRequest) { host.domains << host.domain(request.target_vm_name).not_nil!; nil }
      host.restore_error = Hotdish::Host::Error.new("the agent restarted")
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!)
      BackupSpecSupport.wait_idle
      host.removed.should eq([host.restores.first.target_vm_name])
    end

    it "only waits for a guest agent on vms that have one" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!)
      BackupSpecSupport.wait_idle
      Hotdish.db.writer.exec("UPDATE images SET name = 'iso' WHERE id = 1") if Hotdish.db.reader.query_one?("SELECT 1 FROM images WHERE name = 'iso'", as: Int32).nil?
      Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'iso') WHERE id = ?", vm_id)
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!)
      BackupSpecSupport.wait_idle
      host.restores.map(&.wait_for_agent).should eq([true, false])
    end

    it "skips with an alert when the host cannot fit one" do
      host = setup_env
      host.capacity_value = host.capacity_value.copy_with(disk_total_bytes: 10_i64 * 1024 * 1024 * 1024)
      vm_id = BackupSpecSupport.add_vm("web01")
      make_backup(vm_id)
      Hotdish::Backups::Service.run_drill(Hotdish::VMs::Repo.find?(vm_id).not_nil!).should be_nil
      drill = Hotdish::Backups::Service.drills(vm_id).first
      drill.status.should eq("skipped")
      drill.error.to_s.should start_with("not enough disk")
      host.restores.should be_empty
      BackupSpecSupport.fired("drill_failed").first.message.should contain("skipped")
    end

    it "needs a backup to test" do
      setup_env
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      expect_raises(Hotdish::Backups::NotFound, /no successful backup to run a drill on/) { Hotdish::Backups::Service.run_drill(vm) }
    end
  end

  describe "schedule" do
    it "reads defaults without writing and validates updates" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      schedule = Hotdish::Backups::Schedules.for_vm(vm_id)
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules", as: Int64).should eq(0)
      schedule.frequency.should eq("daily")
      schedule.hour.should eq(3)
      schedule.keep_daily.should eq(7)
      schedule.keep_weekly.should eq(4)
      schedule.drill_interval_days.should eq(0)
      updated = Hotdish::Backups::Schedules.update(vm_id, "weekly", 5, 2, 10, 6, 14, actor)
      updated.summary.should eq("Tuesdays at 05:00")
      Hotdish::Backups::Schedules.for_vm(vm_id).keep_daily.should eq(10)
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "hourly", 5, 2, 10, 6, 14, actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "daily", 24, 2, 10, 6, 14, actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 7, 10, 6, 14, actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 1, 0, 6, 14, actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 1, 5, -1, 14, actor) }
      expect_raises(Hotdish::Backups::ValidationError) { Hotdish::Backups::Schedules.update(vm_id, "daily", 3, 1, 5, 1, 400, actor) }
    end

    it "reports last and next backup" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      last, following = Hotdish::Backups::Service.last_and_next(vm_id)
      last.should be_nil
      following.should_not be_nil
      Hotdish::Backups::Schedules.update(vm_id, "off", 3, 0, 7, 4, 30, actor)
      Hotdish::Backups::Service.last_and_next(vm_id)[1].should be_nil
      id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "x/")
      Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', finished_at = 1700000000 WHERE id = ?", id)
      Hotdish::Backups::Service.last_and_next(vm_id)[0].should eq(1700000000)
    end
  end

  describe "restore requests" do
    it "needs a mode, and in place needs the vm name as confirmation" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      service = Hotdish::Backups::Service
      expect_raises(Hotdish::Backups::ValidationError, /mode must be/) { service.restore(backup_id, "", nil, nil, actor) }
      expect_raises(Hotdish::Backups::ValidationError, /mode must be/) { service.restore(backup_id, "in-place", "web01", nil, actor) }
      expect_raises(Hotdish::Backups::ValidationError, /confirm/) { service.restore(backup_id, "in_place", nil, nil, actor) }
      expect_raises(Hotdish::Backups::ValidationError, /confirm/) { service.restore(backup_id, "in_place", "web02", nil, actor) }
      expect_raises(Hotdish::Backups::ValidationError, /needs a name/) { service.restore(backup_id, "new", nil, nil, actor) }
      expect_raises(Hotdish::Backups::ValidationError, /needs a name/) { service.restore(backup_id, "new", nil, "  ", actor) }
      host.restores.should be_empty
      service.restore(backup_id, "in_place", "web01", nil, actor)
      BackupSpecSupport.wait_idle
      host.restores.size.should eq(1)
    end

    it "hands the host what the panel expects for the backup" do
      host = setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.expected_sha256.should eq("0" * 64)
      request.expected_size_bytes.should eq(10)
      request.expected_virtual_size.should eq(100)
      request.expected_source_bytes.should eq(50)
    end

    it "refuses to restore a backup row with no recorded checksum" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      backup_id = make_backup(vm_id)
      Hotdish.db.writer.exec("UPDATE backups SET sha256 = NULL WHERE id = ?", backup_id)
      expect_raises(Hotdish::Backups::Error, /no recorded checksum/) { Hotdish::Backups::Service.restore(backup_id, "in_place", "web01", nil, actor) }
    end
  end

  describe "backup bookkeeping" do
    it "keeps a succeeded row succeeded when the work after it blows up" do
      host = setup_env
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      Hotdish.db.writer.exec("ALTER TABLE alerts RENAME TO alerts_gone")
      job_id = Hotdish::Backups::Service.backup_now(vm, actor)
      BackupSpecSupport.wait_idle
      Hotdish.db.writer.exec("ALTER TABLE alerts_gone RENAME TO alerts")
      Hotdish::Backups::Service.list(vm.id).first.status.should eq("succeeded")
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      BackupSpecSupport.fired("backup_failed").should be_empty
    end

    it "only ever fails a row that is still running" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "hotdish/web01/20260101T000000Z-5/")
      Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded' WHERE id = ?", id)
      Hotdish::Backups::Store.fail_backup(id, "failed", "late error")
      row = Hotdish::Backups::Store.backup(id).not_nil!
      row.status.should eq("succeeded")
      row.error.should be_nil
    end

    it "gives every backup its own prefix, ending in its id" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      store = Hotdish::Backups::Store
      now = Time.utc(2026, 12, 1, 3, 4, 5)
      first_id, first = store.begin_backup(1_i64, vm_id, "web01", "manual", "hotdish", now).not_nil!
      first.should eq("hotdish/web01/20261201T030405Z-#{first_id}/")
      store.begin_backup(1_i64, vm_id, "web01", "manual", "hotdish", now).should be_nil
      store.fail_backup(first_id, "failed", "x")
      second_id, second = store.begin_backup(1_i64, vm_id, "web01", "manual", "hotdish", now).not_nil!
      second.should_not eq(first)
      second.should eq("hotdish/web01/20261201T030405Z-#{second_id}/")
      Hotdish::Backups::Naming.valid_prefix?(second).should be_true
    end

    it "lets only one of two simultaneous starts through" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      results = Channel({Int64, String}?).new(8)
      8.times do
        spawn { results.send(Hotdish::Backups::Store.begin_backup(1_i64, vm_id, "web01", "manual", "hotdish", Time.utc)) }
      end
      outcomes = Array.new(8) { results.receive }
      outcomes.compact.size.should eq(1)
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE status = 'running'", as: Int64).should eq(1)
    end

    it "refuses a duplicate object prefix at the database" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "hotdish/web01/20260101T000000Z-1/")
      expect_raises(Exception, /UNIQUE/) { Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "hotdish/web01/20260101T000000Z-1/") }
      Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "database", "k")
      Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "database", "k")
    end
  end

  describe "cancel" do
    it "cancels backup jobs and refuses everything else" do
      host = setup_env
      host.backup_delay = 400.milliseconds
      vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
      job_id = Hotdish::Backups::Service.backup_now(vm, actor)
      Hotdish::Backups::Service.cancel(job_id, actor).should be_true
      other = Hotdish::Jobs.enqueue("provision", host_id: 1_i64, actor: "x") { |_| sleep 300.milliseconds }
      expect_raises(Hotdish::Backups::NotFound, /isn't a backup, restore or drill job/) { Hotdish::Backups::Service.cancel(other, actor) }
      expect_raises(Hotdish::Backups::NotFound) { Hotdish::Backups::Service.cancel(99999_i64, actor) }
      Hotdish::Jobs.cancel(other)
      BackupSpecSupport.wait_idle
    end
  end

  describe "last_and_next_all" do
    it "answers for many vms with no writes, using the default schedule where none is saved" do
      setup_env
      a = BackupSpecSupport.add_vm("web01")
      b = BackupSpecSupport.add_vm("web02")
      c = BackupSpecSupport.add_vm("web03")
      Hotdish::Backups::Schedules.update(b, "off", 3, 0, 7, 4, 30, actor)
      id = Hotdish::Backups::Store.insert_backup(1_i64, a, "web01", "manual", "hotdish/web01/20260101T000000Z-9/")
      Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', finished_at = 1700000000 WHERE id = ?", id)
      before = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules", as: Int64)
      result = Hotdish::Backups::Service.last_and_next_all([a, b, c])
      result[a][0].should eq(1700000000)
      result[a][1].should_not be_nil
      result[b][1].should be_nil
      result[c][0].should be_nil
      result[c][1].should_not be_nil
      Hotdish::Backups::Service.last_and_next_all([] of Int64).should be_empty
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules", as: Int64).should eq(before)
    end

    it "does not insert for last_and_next either" do
      setup_env
      vm_id = BackupSpecSupport.add_vm("web01")
      Hotdish::Backups::Service.last_and_next(vm_id)
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules", as: Int64).should eq(0)
    end
  end
end
