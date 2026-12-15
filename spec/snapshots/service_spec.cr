require "./support"

private def service : Hotdish::Snapshots::Service.class
  Hotdish::Snapshots::Service
end

private def actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh", "10.0.0.2")
end

class RefusesNetplan < Hotdish::FakeHost
  def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : Hotdish::HostTypes::ExecResult
    argv == ["netplan", "apply"] ? Hotdish::HostTypes::ExecResult.new(1, "", "bad yaml") : super
  end
end

describe Hotdish::Snapshots::Service do
  describe "names and descriptions" do
    it "generates utc names and steps past ones that are taken" do
      now = Time.utc(2026, 12, 1, 12, 0, 0)
      service.generated_name([] of String, now).should eq("hd-20261201T120000Z")
      service.generated_name(["hd-20261201T120000Z", "hd-20261201T120001Z"], now).should eq("hd-20261201T120002Z")
      service.generated_name([] of String).should match(Hotdish::Snapshots::Service::NAME_PATTERN)
    end

    it "flattens line breaks and refuses more than 200 characters" do
      service.clean_description("  before\nthe\tupgrade  ").should eq("before the upgrade")
      service.clean_description(nil).should eq("")
      service.clean_description("a" * 200).size.should eq(200)
      expect_raises(Hotdish::Snapshots::ValidationError, /at most 200 characters/) { service.clean_description("a" * 201) }
    end
  end

  describe "create" do
    it "takes the snapshot straight away when the host is quick" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      created = service.create(vm, "before the upgrade", actor)
      snapshot = created.snapshot.not_nil!
      snapshot.name.should match(/\Ahd-\d{8}T\d{6}Z\z/)
      snapshot.description.should eq("before the upgrade")
      host.snapshots("web01").map(&.name).should eq([snapshot.name])
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(created.job_id).should eq("succeeded")
      Hotdish::Jobs.find(created.job_id).not_nil!.kind.should eq("snapshot.create")
      SnapshotSpec.audit("snapshot.create").should eq(1)
      SnapshotSpec.audit("snapshot.created").should eq(1)
    end

    it "hands back a job when the host is slow and finishes in the background" do
      host = SnapshotSpec.setup(1.0)
      service.sync_wait = 1.millisecond
      vm = WebHttp.vm("web01")
      created = service.create(vm, "", actor)
      created.snapshot.should be_nil
      Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
      SnapshotSpec.job_status(created.job_id).should eq("succeeded")
      host.snapshots("web01").size.should eq(1)
    end

    it "queues a snapshot without waiting for it" do
      host = SnapshotSpec.setup(1.0)
      service.sync_wait = 5.seconds
      vm = WebHttp.vm("web01")
      started = Time.instant
      created = service.create_without_waiting(vm, "  nightly\nrun  ", actor)
      (Time.instant - started).should be < 1.second
      created.snapshot.should be_nil
      created.name.should match(Hotdish::Snapshots::Service::NAME_PATTERN)
      host.snapshots("web01").should be_empty
      Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
      SnapshotSpec.job_status(created.job_id).should eq("succeeded")
      Hotdish::Jobs.find(created.job_id).not_nil!.kind.should eq("snapshot.create")
      host.snapshots("web01").map(&.name).should eq([created.name])
      host.snapshots("web01").first.description.should eq("nightly run")
      SnapshotSpec.audit("snapshot.create").should eq(1)
      SnapshotSpec.audit("snapshot.created").should eq(1)
    end

    it "gives the same refusals as the waiting version, and audits them" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      5.times { |index| host.add_snapshot("web01", "hd-2026120112000#{index}Z") }
      error = expect_raises(Hotdish::Snapshots::LimitError) { service.create_without_waiting(vm, nil, actor) }
      error.message.should eq("web01 already has 5 snapshots. Delete one first.")
      SnapshotSpec.audit("snapshot.create", "failed").should eq(1)
      expect_raises(Hotdish::Snapshots::ValidationError, /at most 200 characters/) { service.create_without_waiting(vm, "a" * 201, actor) }
    end

    it "refuses a VM that's busy or still being created" do
      SnapshotSpec.setup
      busy = WebHttp.vm("web01")
      Hotdish::VMs::Locks.try_hold(busy.host_id, busy.name).should be_true
      begin
        expect_raises(Hotdish::VMs::BusyError) { service.create_without_waiting(busy, nil, actor) }
      ensure
        Hotdish::VMs::Locks.release(busy.host_id, busy.name)
      end
      fresh = WebHttp.vm("db01", "provisioning")
      expect_raises(Hotdish::VMs::Error, /still being created/) { service.create_without_waiting(fresh, nil, actor) }
    end

    it "leaves the waiting version alone" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      created = service.create(vm, "same as ever", actor)
      created.snapshot.not_nil!.description.should eq("same as ever")
      host.snapshots("web01").size.should eq(1)
    end

    it "refuses a sixth snapshot with a plain message" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      5.times { |index| host.add_snapshot("web01", "hd-2026120112000#{index}Z") }
      error = expect_raises(Hotdish::Snapshots::LimitError) { service.create(vm, "one too many", actor) }
      error.message.should eq("web01 already has 5 snapshots. Delete one first.")
      host.snapshots("web01").size.should eq(5)
      SnapshotSpec.audit("snapshot.create", "failed").should eq(1)
    end

    it "raises the host's error when the snapshot fails inside the wait and audits it" do
      host = SnapshotSpec.setup
      host.snapshot_error = "no space left on the host"
      vm = WebHttp.vm("web01")
      expect_raises(Hotdish::Host::Error, /no space left/) { service.create(vm, "x", actor) }
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      Hotdish::Jobs.recent(1).first.status.should eq("failed")
      SnapshotSpec.audit("snapshot.created", "failed").should eq(1)
      host.snapshots("web01").should be_empty
    end

    it "refuses a description over the limit before touching the host" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      expect_raises(Hotdish::Snapshots::ValidationError) { service.create(vm, "a" * 201, actor) }
      host.snapshot_calls.should be_empty
      Hotdish::Jobs.recent(1).should be_empty
    end

    it "refuses a vm that is not ready, busy, or on a host that is not connected" do
      SnapshotSpec.setup
      provisioning = WebHttp.vm("web01", "provisioning")
      expect_raises(Hotdish::VMs::Error, /still being created/) { service.create(provisioning, "", actor) }
      busy = WebHttp.vm("web02")
      Hotdish::VMs::Locks.claim(busy.host_id, busy.name)
      expect_raises(Hotdish::VMs::BusyError) { service.create(busy, "", actor) }
      Hotdish::VMs::Locks.release(busy.host_id, busy.name)
      Hotdish::Hosts.clear
      expect_raises(Hotdish::VMs::Error, /isn't connected/) { service.create(busy, "", actor) }
    end
  end

  describe "revert" do
    it "needs the vm's name typed" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      expect_raises(Hotdish::Snapshots::ValidationError, /type web01/) { service.revert(vm, SnapshotSpec::FIRST, "web02", actor) }
      expect_raises(Hotdish::Snapshots::ValidationError, /type web01/) { service.revert(vm, SnapshotSpec::FIRST, nil, actor) }
      host.snapshot_calls.should be_empty
      SnapshotSpec.audit("snapshot.revert", "failed").should eq(2)
    end

    it "refuses a protected vm" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01", locked: true)
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      expect_raises(Hotdish::VMs::ProtectedError, /Turn protection off/) { service.revert(vm, SnapshotSpec::FIRST, "web01", actor) }
    end

    it "answers not found for a snapshot that does not exist or has a made up name" do
      SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      expect_raises(Hotdish::Snapshots::NotFoundError) { service.revert(vm, SnapshotSpec::FIRST, "web01", actor) }
      expect_raises(Hotdish::Snapshots::NotFoundError) { service.revert(vm, "../../etc", "web01", actor) }
    end

    it "rolls back in a job, drops newer snapshots and brings the vm back" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      job_id = service.revert(vm, SnapshotSpec::FIRST, "web01", actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(job_id).should eq("succeeded")
      Hotdish::Jobs.find(job_id).not_nil!.kind.should eq("snapshot.revert")
      host.snapshots("web01").map(&.name).should eq([SnapshotSpec::FIRST])
      host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      SnapshotSpec.audit("snapshot.revert").should eq(1)
      SnapshotSpec.audit("snapshot.reverted").should eq(1)
    end

    it "writes the new network settings back after rolling back to a snapshot from before a move" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.1.0/28", "10.0.1.1", ["1.1.1.1"], [] of String, actor)
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 1 WHERE address = '10.0.1.2'", vm.id)
      taken = Time.utc.to_unix - 3600
      host.add_snapshot("web01", SnapshotSpec::FIRST, created_at: taken)
      host.add_snapshot("web01", SnapshotSpec::SECOND, created_at: Time.utc.to_unix)
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, state, created_at, finished_at) VALUES (?, 'web01', 2, 1, 'done', ?, ?)", vm.id, taken + 60, taken + 600)
      Hotdish::Snapshots::MovedNetwork.moved_after?(vm.id, taken).should be_true
      Hotdish::Snapshots::MovedNetwork.moved_after?(vm.id, Time.utc.to_unix).should be_false
      job_id = service.revert(vm, SnapshotSpec::FIRST, "web01", actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(job_id).should eq("succeeded")
      host.file("web01", "/etc/netplan/50-hotdish.yaml").not_nil![0].should contain("10.0.1.2/28")
      Hotdish::Jobs.find(job_id).not_nil!.log.should contain("wrote 10.0.1.2/28 into web01's network settings, since the snapshot predates its move to local")
    end

    it "says the vm refused its network settings instead of saying they're written" do
      SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host = RefusesNetplan.new(1_i64, "local", 0.0, 3)
      Hotdish::Hosts.clear
      Hotdish::Hosts.register(host)
      Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.1.0/28", "10.0.1.1", ["1.1.1.1"], [] of String, actor)
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 1 WHERE address = '10.0.1.2'", vm.id)
      taken = Time.utc.to_unix - 3600
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, state, created_at, finished_at) VALUES (?, 'web01', 2, 1, 'done', ?, ?)", vm.id, taken + 60, taken + 600)
      reporter = Hotdish::Jobs::MemoryReporter.new
      Hotdish::Snapshots::MovedNetwork.restore(host, vm, taken, reporter)
      reporter.lines.last.should contain("bad yaml")
      reporter.lines.none?(&.starts_with?("wrote ")).should be_true
    end

    it "leaves the network alone after rolling back to a snapshot taken since the move, and says so when it can't write it" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.1.0/28", "10.0.1.1", ["1.1.1.1"], [] of String, actor)
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 1 WHERE address = '10.0.1.2'", vm.id)
      taken = Time.utc.to_unix - 3600
      host.add_snapshot("web01", SnapshotSpec::FIRST, created_at: taken)
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, state, created_at, finished_at) VALUES (?, 'web01', 2, 1, 'done', ?, ?)", vm.id, taken - 600, taken - 60)
      job_id = service.revert(vm, SnapshotSpec::FIRST, "web01", actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.file("web01", "/etc/netplan/50-hotdish.yaml").should be_nil
      host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
      host.add_snapshot("web01", SnapshotSpec::SECOND, created_at: taken - 3600)
      job_id = service.revert(vm, SnapshotSpec::SECOND, "web01", actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(job_id).should eq("succeeded")
      Hotdish::Jobs.find(job_id).not_nil!.log.should contain("It's off, so Hot Dish couldn't write the new ones. Start it and set 10.0.1.2/28 from its Console")
    end

    it "audits a failed rollback" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.snapshot_error = "disk is busy"
      job_id = service.revert(vm, SnapshotSpec::FIRST, "web01", actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(job_id).should eq("failed")
      SnapshotSpec.audit("snapshot.reverted", "failed").should eq(1)
    end
  end

  describe "delete" do
    it "merges the snapshot away in a job" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      job_id = service.delete(vm, SnapshotSpec::FIRST, actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      SnapshotSpec.job_status(job_id).should eq("succeeded")
      host.snapshots("web01").map(&.name).should eq([SnapshotSpec::SECOND])
      SnapshotSpec.audit("snapshot.delete").should eq(1)
      SnapshotSpec.audit("snapshot.deleted").should eq(1)
    end

    it "is allowed on a protected vm and refuses a snapshot that is not there" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01", locked: true)
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      expect_raises(Hotdish::Snapshots::NotFoundError) { service.delete(vm, SnapshotSpec::SECOND, actor) }
      service.delete(vm, SnapshotSpec::FIRST, actor)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.snapshots("web01").should be_empty
    end
  end

  describe "list and frozen?" do
    it "lists from the host and knows whether the guest agent will freeze the disk" do
      host = SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      service.list(vm).map(&.name).should eq([SnapshotSpec::FIRST])
      service.frozen?(vm).should be_true
      host.power("web01", Hotdish::HostTypes::PowerAction::Shutdown)
      service.frozen?(vm).should be_false
      Hotdish::Hosts.clear
      service.frozen?(vm).should be_false
    end
  end
end
