require "./support"

describe Hotdish::FakeHost do
  describe "snapshots" do
    it "keeps snapshots in order and refuses bad or repeated names" do
      host = SnapshotSpec.setup
      host.list_snapshots("web01").should be_empty
      host.create_snapshot("web01", SnapshotSpec::FIRST, "first").description.should eq("first")
      host.create_snapshot("web01", SnapshotSpec::SECOND, "")
      host.list_snapshots("web01").map(&.name).should eq([SnapshotSpec::FIRST, SnapshotSpec::SECOND])
      expect_raises(Hotdish::Host::Error, /already has a snapshot/) { host.create_snapshot("web01", SnapshotSpec::FIRST, "") }
      expect_raises(Hotdish::Host::Error, /isn't a snapshot name/) { host.create_snapshot("web01", "mine", "") }
      expect_raises(Hotdish::Host::NotFound) { host.list_snapshots("ghost") }
    end

    it "records whether the vm was running" do
      host = SnapshotSpec.setup
      host.create_snapshot("web01", SnapshotSpec::FIRST, "").domain_state.should eq("running")
      host.create_snapshot("build01", SnapshotSpec::FIRST, "").domain_state.should eq("shutoff")
    end

    it "rolls back by dropping newer snapshots and bringing a running vm back up" do
      host = SnapshotSpec.setup
      host.create_snapshot("web01", SnapshotSpec::FIRST, "")
      host.create_snapshot("web01", SnapshotSpec::SECOND, "")
      reporter = Hotdish::Jobs::MemoryReporter.new
      host.revert_snapshot("web01", SnapshotSpec::FIRST, reporter)
      host.snapshots("web01").map(&.name).should eq([SnapshotSpec::FIRST])
      host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      reporter.lines.last.should contain("back to #{SnapshotSpec::FIRST}")
    end

    it "leaves a stopped vm stopped after a rollback" do
      host = SnapshotSpec.setup
      host.create_snapshot("build01", SnapshotSpec::FIRST, "")
      host.revert_snapshot("build01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new)
      host.domain("build01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
    end

    it "deletes the oldest snapshot by merging its overlay into the base disk, which frees its space" do
      host = SnapshotSpec.setup
      host.add_snapshot("web01", SnapshotSpec::FIRST, disk_bytes: 100_i64)
      host.add_snapshot("web01", SnapshotSpec::SECOND, disk_bytes: 50_i64)
      host.delete_snapshot("web01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new)
      host.snapshots("web01").map { |snapshot| {snapshot.name, snapshot.disk_bytes} }.should eq([{SnapshotSpec::SECOND, 50_i64}])
    end

    it "deletes a newer snapshot by folding its overlay into the one below" do
      host = SnapshotSpec.setup
      host.add_snapshot("web01", SnapshotSpec::FIRST, disk_bytes: 100_i64)
      host.add_snapshot("web01", SnapshotSpec::SECOND, disk_bytes: 50_i64)
      host.delete_snapshot("web01", SnapshotSpec::SECOND, Hotdish::Jobs::MemoryReporter.new)
      host.snapshots("web01").map { |snapshot| {snapshot.name, snapshot.disk_bytes} }.should eq([{SnapshotSpec::FIRST, 150_i64}])
    end

    it "raises not found for a snapshot that is not there" do
      host = SnapshotSpec.setup
      expect_raises(Hotdish::Host::NotFound) { host.revert_snapshot("web01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new) }
      expect_raises(Hotdish::Host::NotFound) { host.delete_snapshot("web01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new) }
    end

    it "deletes all of them newest first" do
      host = SnapshotSpec.setup
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      host.delete_all_snapshots("web01", Hotdish::Jobs::MemoryReporter.new)
      host.snapshots("web01").should be_empty
      host.snapshot_calls.should eq(["delete web01 #{SnapshotSpec::SECOND}", "delete web01 #{SnapshotSpec::FIRST}"])
    end

    it "fails every call when told to" do
      host = SnapshotSpec.setup
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.snapshot_error = "no space left"
      expect_raises(Hotdish::Host::Error, /no space left/) { host.create_snapshot("web01", SnapshotSpec::SECOND, "") }
      expect_raises(Hotdish::Host::Error, /no space left/) { host.revert_snapshot("web01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new) }
      expect_raises(Hotdish::Host::Error, /no space left/) { host.delete_snapshot("web01", SnapshotSpec::FIRST, Hotdish::Jobs::MemoryReporter.new) }
    end

    it "refuses to grow a disk with snapshots and forgets them when the vm goes" do
      host = SnapshotSpec.setup
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      expect_raises(Hotdish::Host::Error, /delete them before growing/) { host.grow_disk("web01", 50_i64) }
      host.remove_domain("web01")
      host.snapshots("web01").should be_empty
    end
  end
end
