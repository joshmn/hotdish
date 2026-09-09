require "../spec_helper"
require "./support/snapshot_script"
require "./support/stubs"

private def setup(names : Array(String) = [] of String, state : String = "running") : {SpecSupport::Harness, SpecSupport::SnapshotScript}
  harness = SpecSupport::Harness.new
  harness.host.block_poll_interval = 0.seconds
  script = SpecSupport::SnapshotScript.new(harness.runner, names)
  script.state = state
  script.lay_out
  script.install
  {harness, script}
end

private def overlay(name : String) : String
  SpecSupport::SnapshotScript.overlay(name)
end

private def base : String
  SpecSupport::SnapshotScript.base
end

private def as_foreign_owner(&) : Nil
  Hotdish::DiskOwner.uid = "someone-else"
  yield
ensure
  Hotdish::DiskOwner.uid = LibC.getuid.to_s
end

private def handbacks(harness : SpecSupport::Harness) : Array(String)
  harness.runner.calls.select { |call| call.command == "sudo" && call.args[0, 3] == ["-n", Hotdish::Paths.helper, "own-vm-disk"] }.map(&.args[3])
end

private def call_index(harness : SpecSupport::Harness, &block : SpecSupport::ScriptedRunner::Call -> Bool) : Int32
  harness.runner.calls.index(&block).not_nil!
end

private def reporter : Hotdish::Jobs::MemoryReporter
  Hotdish::Jobs::MemoryReporter.new
end

private def restore_request(mode : Hotdish::HostTypes::RestoreMode, target : String) : Hotdish::HostTypes::RestoreRequest
  s3 = Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
  Hotdish::HostTypes::RestoreRequest.new(mode, "web01", target, "hotdish/web01/1/", s3, "AGE-SECRET-KEY-1", nil, 2, 2048_i64, "ubuntu24.04", "kvm", "0" * 64, 1_i64, 1_i64, 1_i64)
end

describe "Hotdish::LocalHost snapshots" do
  describe "#list_snapshots" do
    it "reads names, descriptions, times, state and overlay sizes" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      File.write(overlay(SpecSupport::FIRST_SNAPSHOT), "x" * 8192)
      File.write(overlay(SpecSupport::SECOND_SNAPSHOT), "x" * 1024)
      list = harness.host.list_snapshots("web01")
      list.map(&.name).should eq([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      list[0].description.should eq("before the nginx upgrade")
      list[0].created_at.should eq(1796126400_i64)
      list[0].domain_state.should eq("running")
      list[0].disk_bytes.should eq(8192_i64)
      list[1].description.should eq("")
      list[1].disk_bytes.should eq(1024_i64)
      script.virsh_calls("snapshot-list").first.args.should eq(["-c", "qemu:///system", "snapshot-list", "web01", "--name", "--topological"])
    end

    it "reports a shut off domain's snapshot as shutoff" do
      harness, _ = setup([SpecSupport::FIRST_SNAPSHOT], "shut off")
      harness.host.list_snapshots("web01").first.domain_state.should eq("shutoff")
    end

    it "is empty with no snapshots and ignores snapshots hotdish did not make" do
      harness, _ = setup
      harness.host.list_snapshots("web01").should be_empty
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      harness.runner.on("virsh", "-c", "qemu:///system", "snapshot-list", stdout: SpecSupport.fixture("local_host/snapshot_list_mixed.txt"))
      harness.host.list_snapshots("web01").map(&.name).should eq([SpecSupport::FIRST_SNAPSHOT])
      script.virsh_calls("snapshot-dumpxml").size.should eq(1)
    end

    it "raises not found for a missing domain and refuses odd names" do
      harness, _ = setup
      harness.runner.on("virsh", "-c", "qemu:///system", "snapshot-list", stderr: "error: failed to get domain 'ghost'", exit_code: 1)
      expect_raises(Hotdish::Host::NotFound) { harness.host.list_snapshots("ghost") }
      expect_raises(Hotdish::Host::Error, /isn't a valid VM name/) { harness.host.list_snapshots("Bad Name") }
    end
  end

  describe "#create_snapshot" do
    it "takes a frozen external disk-only snapshot when the guest agent answers" do
      harness, script = setup
      info = harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "before the nginx upgrade")
      info.name.should eq(SpecSupport::FIRST_SNAPSHOT)
      call = script.virsh_calls("snapshot-create-as").first
      call.args[3].should eq("web01")
      call.args.should contain("--disk-only")
      call.args.should contain("--atomic")
      call.args.should contain("--quiesce")
      call.args[call.args.index("--description").not_nil! + 1].should eq("before the nginx upgrade")
      call.args.should contain("vda,file=#{overlay(SpecSupport::FIRST_SNAPSHOT)},snapshot=external,driver=qcow2")
      call.args.should contain("sda,snapshot=no")
    end

    it "skips the freeze when the guest agent is not answering" do
      harness, script = setup
      harness.runner.agent_failure("error: Guest agent is not responding: QEMU guest agent is not connected")
      harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "")
      call = script.virsh_calls("snapshot-create-as").first
      call.args.should_not contain("--quiesce")
      call.args.should contain("--atomic")
      call.args.should_not contain("--description")
    end

    it "does not use atomic or quiesce on a stopped domain" do
      harness, script = setup([] of String, "shut off")
      harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "cold")
      call = script.virsh_calls("snapshot-create-as").first
      call.args.should_not contain("--atomic")
      call.args.should_not contain("--quiesce")
    end

    it "retries once without the freeze when libvirt cannot quiesce" do
      harness, script = setup
      script.create_failures << "error: internal error: unable to execute QEMU agent command 'guest-fsfreeze-freeze': quiesce failed"
      harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "")
      calls = script.virsh_calls("snapshot-create-as")
      calls.size.should eq(2)
      calls[0].args.should contain("--quiesce")
      calls[1].args.should_not contain("--quiesce")
    end

    it "raises a failure that is not about freezing" do
      harness, script = setup
      script.create_failures << "error: operation failed: domain is being migrated"
      expect_raises(Hotdish::Host::Error, /being migrated/) { harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "") }
      script.virsh_calls("snapshot-create-as").size.should eq(1)
    end

    it "names the next overlay after the first snapshot's base" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      harness.host.create_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, "")
      call = script.virsh_calls("snapshot-create-as").first
      call.args.should contain("vda,file=#{overlay(SpecSupport::SECOND_SNAPSHOT)},snapshot=external,driver=qcow2")
    end

    it "refuses bad names and duplicates" do
      harness, _ = setup([SpecSupport::FIRST_SNAPSHOT])
      expect_raises(Hotdish::Host::Error, /isn't a snapshot name/) { harness.host.create_snapshot("web01", "mine", "") }
      expect_raises(Hotdish::Host::Error, /already has a snapshot/) { harness.host.create_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, "") }
    end
  end

  describe "#revert_snapshot" do
    it "stops the domain, rebuilds the overlay on the layer below, drops newer snapshots and starts again" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      File.write(overlay(SpecSupport::FIRST_SNAPSHOT), "old first")
      work = reporter
      harness.host.revert_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, work)
      script.virsh_calls("destroy").size.should eq(1)
      create = harness.runner.calls.find { |call| call.command == "qemu-img" && call.args[0] == "create" }.not_nil!
      create.args.should eq(["create", "-f", "qcow2", "-b", base, "-F", "qcow2", "#{overlay(SpecSupport::FIRST_SNAPSHOT)}.revert"])
      script.defined.size.should eq(1)
      script.defined.first.should contain("<source file=\"#{overlay(SpecSupport::FIRST_SNAPSHOT)}\"/>")
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_false
      File.exists?("#{overlay(SpecSupport::FIRST_SNAPSHOT)}.revert").should be_false
      File.read(overlay(SpecSupport::FIRST_SNAPSHOT)).should eq("")
      script.names.should eq([SpecSupport::FIRST_SNAPSHOT])
      script.state.should eq("running")
      script.virsh_calls("snapshot-delete").map(&.args[4]).should eq([SpecSupport::SECOND_SNAPSHOT])
      script.virsh_calls("snapshot-delete").first.args.should contain("--metadata")
      work.lines.last.should contain("back to #{SpecSupport::FIRST_SNAPSHOT}")
    end

    it "builds on the previous overlay when rolling back to a later snapshot" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter)
      create = harness.runner.calls.find { |call| call.command == "qemu-img" && call.args[0] == "create" }.not_nil!
      create.args[4].should eq(overlay(SpecSupport::FIRST_SNAPSHOT))
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      script.virsh_calls("snapshot-delete").should be_empty
      script.names.size.should eq(2)
    end

    it "hands the chain back to hotdish after stopping the domain and before building the new overlay" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      as_foreign_owner { harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter) }
      handbacks(harness).should eq([base, overlay(SpecSupport::FIRST_SNAPSHOT), overlay(SpecSupport::SECOND_SNAPSHOT)])
      destroyed = call_index(harness) { |call| call.command == "virsh" && call.args[2]? == "destroy" }
      handed = call_index(harness) { |call| call.command == "sudo" }
      info = call_index(harness) { |call| call.command == "qemu-img" }
      (destroyed < handed).should be_true
      (handed < info).should be_true
      script.state.should eq("running")
    end

    it "keeps every file and starts the domain again when the helper won't hand a layer back" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "own-vm-disk", stderr: "hotdish-helper: web01 is running, libvirt keeps its disk files until it's shut off\n", exit_code: 2)
      error = expect_raises(Hotdish::Host::Error) do
        as_foreign_owner { harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter) }
      end
      error.message.not_nil!.should contain("couldn't hand it back to hotdish: web01 is running")
      harness.runner.ran?("qemu-img").should be_false
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_true
      script.names.size.should eq(2)
      script.state.should eq("running")
    end

    it "doesn't call the helper for files hotdish already owns" do
      harness, _ = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter)
      handbacks(harness).should be_empty
    end

    it "drops the chain libvirt stored for the old top so the domain starts on the rebuilt overlay" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.stored_chain = [overlay(SpecSupport::FIRST_SNAPSHOT), base]
      harness.host.revert_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.defined.size.should eq(1)
      script.defined.first.should contain("<source file=\"#{overlay(SpecSupport::FIRST_SNAPSHOT)}\"/>")
      script.defined.first.should_not contain("backingStore")
    end

    it "leaves a stopped domain stopped" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT], "shut off")
      harness.host.revert_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.virsh_calls("destroy").should be_empty
      script.virsh_calls("start").should be_empty
    end

    it "changes nothing and starts the domain again when the new overlay cannot be made" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.qemu_img_create_failure = "qemu-img: Could not create file: No space left on device"
      expect_raises(Hotdish::Shell::Error, /No space left/) { harness.host.revert_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_true
      script.names.size.should eq(2)
      script.state.should eq("running")
    end

    it "keeps every file when libvirt will not take the new definition" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.define_failure = "error: operation failed: domain 'web01' already exists with uuid"
      expect_raises(Hotdish::Host::Error, /already exists/) { harness.host.revert_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_true
      File.exists?("#{overlay(SpecSupport::FIRST_SNAPSHOT)}.revert").should be_false
      script.state.should eq("running")
    end

    it "raises not found for a snapshot that is not there" do
      harness, _ = setup([SpecSupport::FIRST_SNAPSHOT])
      expect_raises(Hotdish::Host::NotFound) { harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter) }
    end
  end

  describe "#delete_snapshot" do
    it "merges the newest snapshot of a running domain with an active commit, then pivots" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.job_replies = [
        SpecSupport.fixture("local_host/blockjob_info_active.txt"),
        SpecSupport.fixture("local_host/blockjob_info_ready.txt"),
      ]
      work = reporter
      harness.host.delete_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, work)
      commit = script.commits.first
      commit.should eq(["-c", "qemu:///system", "blockcommit", "web01", "vda", "--base", overlay(SpecSupport::FIRST_SNAPSHOT), "--active"])
      script.virsh_calls("blockjob").any? { |call| call.args.includes?("--pivot") }.should be_true
      work.updates.map(&.percent).compact.should eq([57.0, 100.0])
      script.names.should eq([SpecSupport::FIRST_SNAPSHOT])
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_false
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      script.active.should eq(overlay(SpecSupport::FIRST_SNAPSHOT))
      script.virsh_calls("snapshot-delete").first.args[4].should eq(SpecSupport::SECOND_SNAPSHOT)
    end

    it "points the stored definition at the base after the last snapshot is merged" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_ready.txt")]
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.commits.first.should contain(base)
      script.active.should eq(base)
      script.names.should be_empty
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_false
    end

    it "pivots when virsh prints the progress on stderr, as libvirt 10 does" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      harness.runner.handle do |command, args, _|
        next unless command == "virsh" && args[2]? == "blockjob" && args.includes?("--info")
        SpecSupport::ScriptedRunner.result("\n\n", "Active Block Commit: [100.00 %]")
      end
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.virsh_calls("blockjob").count { |call| call.args.includes?("--pivot") }.should eq(1)
      script.active.should eq(base)
      script.names.should be_empty
    end

    it "keeps trying to pivot until the job is ready" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_ready.txt")] * 5
      script.pivot_error = "error: block copy still active: disk not ready for pivot yet"
      script.pivot_failures = 2
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.virsh_calls("blockjob").count { |call| call.args.includes?("--pivot") }.should eq(3)
      script.names.should be_empty
    end

    it "gives up on a pivot that never works and aborts the job" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_ready.txt")] * 25
      script.pivot_error = "error: block copy still active: disk not ready for pivot yet"
      expect_raises(Hotdish::Host::Error, /not ready for pivot/) { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      script.virsh_calls("blockjob").count { |call| call.args.includes?("--pivot") }.should eq(20)
      script.virsh_calls("blockjob").any? { |call| call.args.includes?("--abort") }.should be_true
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      script.names.size.should eq(1)
    end

    it "commits a middle snapshot's range and checks the chain before deleting anything" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_commit.txt")]
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.commits.first.should eq(["-c", "qemu:///system", "blockcommit", "web01", "vda", "--base", base, "--top", overlay(SpecSupport::FIRST_SNAPSHOT)])
      script.names.should eq([SpecSupport::SECOND_SNAPSHOT])
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_false
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_true
      script.virsh_calls("blockjob").none? { |call| call.args.includes?("--pivot") }.should be_true
    end

    it "keeps the files and the snapshot when the chain still points at the merged overlay" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.stale_overlay = overlay(SpecSupport::FIRST_SNAPSHOT)
      expect_raises(Hotdish::Host::Error, /still points at/) { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      script.names.size.should eq(2)
    end

    it "aborts the block job when the merge is cancelled" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_active.txt")]
      work = reporter
      work.cancelled = true
      expect_raises(Hotdish::Jobs::Cancelled) { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, work) }
      script.virsh_calls("blockjob").any? { |call| call.args.includes?("--abort") }.should be_true
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
    end

    it "uses qemu-img on a stopped domain and repoints it when the newest snapshot goes" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      harness.host.delete_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter)
      commit = harness.runner.calls.find { |call| call.command == "qemu-img" && call.args[0] == "commit" }.not_nil!
      commit.args.should eq(["commit", "-d", "-f", "qcow2", "-b", overlay(SpecSupport::FIRST_SNAPSHOT), overlay(SpecSupport::SECOND_SNAPSHOT)])
      script.commits.should be_empty
      script.active.should eq(overlay(SpecSupport::FIRST_SNAPSHOT))
      File.exists?(overlay(SpecSupport::SECOND_SNAPSHOT)).should be_false
      script.names.should eq([SpecSupport::FIRST_SNAPSHOT])
    end

    it "hands every layer back to hotdish before qemu-img touches a stopped domain's chain" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      File.write("#{overlay(SpecSupport::FIRST_SNAPSHOT)}.revert", "")
      File.write(Hotdish::Paths.disk("web01-old"), "")
      as_foreign_owner { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      handbacks(harness).should eq([base, overlay(SpecSupport::FIRST_SNAPSHOT), overlay(SpecSupport::SECOND_SNAPSHOT)])
      handed = harness.runner.calls.rindex { |call| call.command == "sudo" }.not_nil!
      commit = call_index(harness) { |call| call.command == "qemu-img" && call.args[0] == "commit" }
      (handed < commit).should be_true
      script.names.should eq([SpecSupport::SECOND_SNAPSHOT])
    end

    it "merges nothing when the helper won't hand a stopped domain's layers back" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "own-vm-disk", stderr: "sudo: a password is required\n", exit_code: 1)
      expect_raises(Hotdish::Host::Error, /couldn't hand it back to hotdish: sudo: a password is required/) do
        as_foreign_owner { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      end
      harness.runner.ran?("qemu-img").should be_false
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_true
      script.names.size.should eq(2)
    end

    it "checks a running merge through libvirt's chain without reading files libvirt owns" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      as_foreign_owner { harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter) }
      handbacks(harness).should be_empty
      harness.runner.ran?("qemu-img").should be_false
      script.virsh_calls("dumpxml").any? { |call| !call.args.includes?("--inactive") }.should be_true
      script.names.should eq([SpecSupport::SECOND_SNAPSHOT])
    end

    it "forgets the stored chain through a merged middle snapshot of a stopped domain" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      script.stored_chain = [overlay(SpecSupport::FIRST_SNAPSHOT), base]
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.defined.size.should eq(1)
      script.defined.first.should contain("<source file=\"#{overlay(SpecSupport::SECOND_SNAPSHOT)}\"/>")
      script.defined.first.should_not contain("backingStore")
    end

    it "forgets the stored chain when a stopped domain goes back to its base" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT], "shut off")
      script.stored_chain = [base]
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      script.defined.size.should eq(1)
      script.defined.first.should contain("<source file=\"#{base}\"/>")
      script.defined.first.should_not contain("backingStore")
    end

    it "rebases the overlay above when a stopped domain's middle snapshot goes" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      harness.host.delete_snapshot("web01", SpecSupport::FIRST_SNAPSHOT, reporter)
      rebase = harness.runner.calls.find { |call| call.command == "qemu-img" && call.args[0] == "rebase" }.not_nil!
      rebase.args.should eq(["rebase", "-u", "-f", "qcow2", "-F", "qcow2", "-b", base, overlay(SpecSupport::SECOND_SNAPSHOT)])
      script.defined.should be_empty
      File.exists?(overlay(SpecSupport::FIRST_SNAPSHOT)).should be_false
      script.names.should eq([SpecSupport::SECOND_SNAPSHOT])
    end
  end

  describe "#delete_all_snapshots" do
    it "deletes the newest first" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT], "shut off")
      harness.host.delete_all_snapshots("web01", reporter)
      script.virsh_calls("snapshot-delete").map(&.args[4]).should eq([SpecSupport::SECOND_SNAPSHOT, SpecSupport::FIRST_SNAPSHOT])
      script.names.should be_empty
      script.active.should eq(base)
    end
  end

  describe "timeouts" do
    it "gives every snapshot call a timeout" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT, SpecSupport::SECOND_SNAPSHOT])
      script.job_replies = [SpecSupport.fixture("local_host/blockjob_info_ready.txt")]
      harness.host.create_snapshot("web01", "hd-20261201T140000Z", "x")
      harness.host.revert_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter)
      harness.host.delete_snapshot("web01", SpecSupport::SECOND_SNAPSHOT, reporter)
      calls = harness.runner.calls.select { |call| call.command == "virsh" && call.args[0]? == "-c" || call.command == "qemu-img" }
      calls.should_not be_empty
      calls.select { |call| call.timeout.nil? }.map { |call| "#{call.command} #{call.args.join(" ")}" }.should be_empty
    end
  end

  describe "#restore" do
    it "deletes snapshots before an in place restore reaches the pipeline" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT], "shut off")
      Hotdish::Backups::LocalPipeline.restore_calls.clear
      harness.host.restore(restore_request(Hotdish::HostTypes::RestoreMode::InPlace, "web01"), reporter)
      script.virsh_calls("snapshot-delete").map(&.args[4]).should eq([SpecSupport::FIRST_SNAPSHOT])
      script.names.should be_empty
      Hotdish::Backups::LocalPipeline.restore_calls.size.should eq(1)
    end

    it "carries on to the pipeline when the domain is not defined" do
      harness, _ = setup
      harness.runner.on("virsh", "-c", "qemu:///system", "snapshot-list", stderr: "error: failed to get domain 'web01'", exit_code: 1)
      Hotdish::Backups::LocalPipeline.restore_calls.clear
      harness.host.restore(restore_request(Hotdish::HostTypes::RestoreMode::InPlace, "web01"), reporter)
      Hotdish::Backups::LocalPipeline.restore_calls.size.should eq(1)
    end

    it "leaves as-new restores alone" do
      harness, script = setup([SpecSupport::FIRST_SNAPSHOT], "shut off")
      Hotdish::Backups::LocalPipeline.restore_calls.clear
      harness.host.restore(restore_request(Hotdish::HostTypes::RestoreMode::AsNew, "web02"), reporter)
      script.virsh_calls("snapshot-delete").should be_empty
      Hotdish::Backups::LocalPipeline.restore_calls.size.should eq(1)
    end
  end
end
