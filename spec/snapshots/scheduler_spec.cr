require "./support"

private ZONE = Time::Location.fixed("minus6", -6 * 3600)
private GB   = 1024_i64 * 1024 * 1024

private def at(h : Int32, min : Int32 = 0, day : Int32 = 3) : Time
  Time.local(2026, 12, day, h, min, 0, location: ZONE)
end

private def scheduler : Hotdish::Snapshots::Scheduler.class
  Hotdish::Snapshots::Scheduler
end

private def setup_scheduler(scale : Float64 = 0.0) : Hotdish::FakeHost
  host = SnapshotSpec.setup(scale)
  scheduler.reset!
  scheduler.poll_interval = 10.milliseconds
  scheduler.job_timeout = 20.seconds
  host
end

private def daily(vm : Hotdish::VMs::VM, **fields) : Nil
  values = {"frequency" => "daily", "hour" => "2", "minute" => "0"}
  fields.each { |key, value| values[key.to_s] = value.to_s }
  Hotdish::Snapshots::Policy.save(vm, Hotdish::Snapshots::Policy.parse(values), Hotdish::Audit::Actor.system)
end

private def last_run(vm : Hotdish::VMs::VM) : Hotdish::Snapshots::Store::LastRun
  Hotdish::Snapshots::Store.last_run(vm.id).not_nil!
end

private def firing(rule : String, subject : String) : String?
  Hotdish::Monitoring::Alerts.firing_for(rule).find { |alert| alert.subject == subject }.try(&.message)
end

class LowDiskHost < Hotdish::FakeHost
  def capacity : Hotdish::HostTypes::Capacity
    super.copy_with(disk_total_bytes: 1000_i64 * GB, disk_free_bytes: 50_i64 * GB)
  end
end

describe Hotdish::Snapshots::Scheduler do
  it "does nothing while the schedule is off, which is the default" do
    host = setup_scheduler
    WebHttp.vm("web01")
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("web01").should be_empty
    Hotdish::Snapshots::Store.last_run(1_i64).should be_nil
  end

  it "takes a snapshot on time through the snapshot service and marks it automatic" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    scheduler.tick(at(1, 59), inline: true)
    host.snapshots("web01").should be_empty
    scheduler.tick(at(2, 1), inline: true)
    taken = host.snapshots("web01")
    taken.size.should eq(1)
    taken.first.description.should eq("Automatic, daily")
    Hotdish::Snapshots::Store.autos(vm.id).should eq(Set{taken.first.name})
    run = last_run(vm)
    run.status.should eq("succeeded")
    run.snapshot.should eq(taken.first.name)
    run.slot_at.should eq(at(2).to_unix)
    job = Hotdish::Jobs.find(run.job_id.not_nil!).not_nil!
    job.kind.should eq("snapshot.create")
    job.actor.should eq("schedule")
    job.subject.type.should eq("vm")
    job.subject.id.should eq(vm.id)
    job.subject.label.should eq("web01")
    job.params.should contain("\"automatic\":\"yes\"")
    SnapshotSpec.audit("snapshot.create").should eq(1)
    SnapshotSpec.audit("snapshot.created").should eq(1)
    scheduler.tick(at(2, 30), inline: true)
    host.snapshots("web01").size.should eq(1)
  end

  it "skips a stopped vm when the schedule only runs while it's running, and doesn't retry that slot" do
    host = setup_scheduler
    vm = WebHttp.vm("build01")
    daily(vm)
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("build01").should be_empty
    run = last_run(vm)
    run.status.should eq("skipped")
    run.reason.should eq("it isn't running, and the schedule only takes snapshots while the VM is running")
    scheduler.tick(at(2, 30), inline: true)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM snapshot_runs WHERE vm_id = ?", vm.id, as: Int64).should eq(1)
  end

  it "takes a stopped vm's snapshot when the schedule says to" do
    host = setup_scheduler
    vm = WebHttp.vm("build01")
    daily(vm, running_only: "false")
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("build01").size.should eq(1)
  end

  it "skips while the server is offline and tries again once it's back" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    host.online = false
    scheduler.tick(at(2, 1), inline: true)
    last_run(vm).reason.should eq("its host is offline")
    host.online = true
    scheduler.tick(at(2, 5), inline: true)
    host.snapshots("web01").should be_empty
    scheduler.tick(at(2, 12), inline: true)
    host.snapshots("web01").size.should eq(1)
  end

  it "skips while another job runs on the vm and names it plainly" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    {
      "backup"          => "a backup or restore is running on it",
      "vm.move"         => "it's moving to another host",
      "snapshot.delete" => "another snapshot job is running on it",
      "vm.rescue"       => "it's booted into rescue mode",
      "vm.resize"       => "another job (vm.resize) is running on it",
    }.each do |kind, reason|
      Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'web01', ?, 'running', 'josh')", vm.id, kind)
      scheduler.reset!
      scheduler.tick(at(2, 1), inline: true)
      host.snapshots("web01").should be_empty
      last_run(vm).reason.should eq(reason)
      Hotdish.db.writer.exec("DELETE FROM snapshot_runs")
      Hotdish.db.writer.exec("DELETE FROM jobs")
    end
  end

  it "skips while a backup row is still running even when its job has finished or is held" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at) VALUES (1, ?, 'web01', 'scheduled', 'hotdish/web01/x/', 'running', ?)", vm.id, at(1, 50).to_unix)
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("web01").should be_empty
    last_run(vm).reason.should eq("a backup or restore is running on it")
  end

  it "makes the next backup a full one when it takes or deletes an automatic snapshot" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, keep: "1")
    Hotdish::Backups::ChainReset.at(vm.id).should be_nil
    host.add_snapshot("web01", "hd-20261201T080000Z", "Automatic, daily", at(2).to_unix - 86400)
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261201T080000Z")
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("web01").map(&.name).should_not contain("hd-20261201T080000Z")
    host.snapshots("web01").size.should eq(1)
    reasons = Hotdish.db.reader.query_all("SELECT action FROM audit_log WHERE action IN ('snapshot.created', 'snapshot.deleted') ORDER BY id", as: String)
    reasons.should eq(["snapshot.created", "snapshot.deleted"])
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("snapshot deleted")
    Hotdish.db.writer.exec("DELETE FROM backup_chain_resets")
    Hotdish::Snapshots::Service.create(vm, "", Hotdish::Snapshots::Scheduler::ACTOR, automatic: true)
    Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("snapshot taken")
  end

  it "skips a vm that's moving" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id) VALUES (?, 'web01', 1, 2)", vm.id)
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("web01").should be_empty
    last_run(vm).reason.should eq("it's moving to another host")
  end

  it "skips and raises an alert while the server's disk is low, and clears it once there's room" do
    setup_scheduler
    low = LowDiskHost.new(1_i64, "local", 0.0, 3)
    Hotdish::Hosts.clear
    Hotdish::Hosts.register(low)
    Hotdish::Settings.set("capacity.disk_min_free_percent", "10")
    vm = WebHttp.vm("web01")
    daily(vm)
    scheduler.tick(at(2, 1), inline: true)
    low.snapshots("web01").should be_empty
    last_run(vm).reason.should eq("its host's disk is 5% free, under the 10% minimum")
    firing("snapshot_disk_low", "host:local").not_nil!.should eq("Automatic snapshots on local are paused. Its disk is 5% free, under the 10% minimum. Free up space or delete old snapshots.")
    Hotdish::Settings.set("capacity.disk_min_free_percent", "4")
    scheduler.tick(at(2, 12), inline: true)
    low.snapshots("web01").size.should eq(1)
    firing("snapshot_disk_low", "host:local").should be_nil
  end

  it "deletes the oldest automatic snapshots beyond the number to keep and never touches manual ones" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, keep: "2")
    now = at(2, 1).to_unix
    host.add_snapshot("web01", "hd-20261101T080000Z", "mine", now - 40 * 86400)
    ["hd-20261201T080000Z", "hd-20261202T080000Z"].each_with_index do |name, index|
      host.add_snapshot("web01", name, "Automatic, daily", now - (2 - index) * 86400)
      Hotdish::Snapshots::Store.mark_auto(vm.id, name)
    end
    scheduler.tick(at(2, 1), inline: true)
    names = host.snapshots("web01").map(&.name)
    names.size.should eq(3)
    names.first.should eq("hd-20261101T080000Z")
    names.should_not contain("hd-20261201T080000Z")
    names.should contain("hd-20261202T080000Z")
    host.snapshot_calls.select(&.starts_with?("delete")).should eq(["delete web01 hd-20261201T080000Z"])
    SnapshotSpec.audit("snapshot.deleted").should eq(1)
  end

  it "deletes automatic snapshots past the age limit on the hourly sweep, even with the schedule off" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, frequency: "off", max_age_days: "7")
    now = at(9).to_unix
    host.add_snapshot("web01", "hd-20261101T080000Z", "Automatic, daily", now - 10 * 86400)
    host.add_snapshot("web01", "hd-20261101T090000Z", "mine", now - 10 * 86400 + 3600)
    host.add_snapshot("web01", "hd-20261130T080000Z", "Automatic, daily", now - 3 * 86400)
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261101T080000Z")
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261130T080000Z")
    scheduler.tick(at(9), inline: true)
    host.snapshots("web01").map(&.name).sort.should eq(["hd-20261101T090000Z", "hd-20261130T080000Z"])
    host.add_snapshot("web01", "hd-20261101T100000Z", "Automatic, daily", now - 10 * 86400)
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261101T100000Z")
    scheduler.tick(at(9, 30), inline: true)
    host.snapshots("web01").size.should eq(3)
    scheduler.tick(at(10, 1), inline: true)
    host.snapshots("web01").size.should eq(2)
  end

  it "deletes the oldest automatic ones while over the space limit" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, frequency: "off", keep: "5", max_age_days: "0", max_gb: "5")
    now = at(9).to_unix
    {"hd-20261201T010000Z" => 4_i64, "hd-20261201T020000Z" => 3_i64, "hd-20261201T030000Z" => 1_i64}.each_with_index do |(name, gb), index|
      host.add_snapshot("web01", name, "Automatic, daily", now - 3600 * (3 - index), gb * GB)
      Hotdish::Snapshots::Store.mark_auto(vm.id, name)
    end
    scheduler.tick(at(9), inline: true)
    host.snapshots("web01").map(&.name).should eq(["hd-20261201T020000Z", "hd-20261201T030000Z"])
    host.snapshot_calls.should eq(["delete web01 hd-20261201T010000Z"])
    firing("snapshot_space", "vm:web01").should be_nil
  end

  it "alerts instead of deleting when manual snapshots alone are over the space limit" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, frequency: "off", max_gb: "5")
    now = at(9).to_unix
    host.add_snapshot("web01", "hd-20261201T010000Z", "mine", now - 7200, 8_i64 * GB)
    scheduler.tick(at(9), inline: true)
    host.snapshots("web01").size.should eq(1)
    host.snapshot_calls.should be_empty
    firing("snapshot_space", "vm:web01").should eq("web01's snapshots use 8 GB, over its 5 GB limit, and all of them were taken by hand. Hot Dish never deletes those on its own. Delete some on the VM's Protect tab.")
    host.delete_snapshot("web01", "hd-20261201T010000Z", Hotdish::Jobs::MemoryReporter.new)
    scheduler.tick(at(10, 1), inline: true)
    firing("snapshot_space", "vm:web01").should be_nil
  end

  it "makes room by deleting the oldest automatic snapshot when the vm is full" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, keep: "5")
    now = at(2, 1).to_unix
    host.add_snapshot("web01", "hd-20261130T010000Z", "Automatic, daily", now - 5 * 86400)
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261130T010000Z")
    4.times { |index| host.add_snapshot("web01", "hd-2026120#{index + 1}T010000Z", "mine", now - (4 - index) * 3600) }
    scheduler.tick(at(2, 1), inline: true)
    names = host.snapshots("web01").map(&.name)
    names.size.should eq(5)
    names.should_not contain("hd-20261130T010000Z")
    last_run(vm).status.should eq("succeeded")
  end

  it "skips for good when the vm is full of snapshots taken by hand" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    5.times { |index| host.add_snapshot("web01", "hd-2026120#{index + 1}T010000Z", "mine") }
    scheduler.tick(at(2, 1), inline: true)
    host.snapshots("web01").size.should eq(5)
    host.snapshot_calls.should be_empty
    run = last_run(vm)
    run.status.should eq("skipped")
    run.reason.should eq("it already has 5 snapshots, all taken by hand, so Hot Dish has none it can delete to make room. Delete one on its Protect tab")
  end

  it "records a failed snapshot and tries again ten minutes later" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm)
    host.snapshot_error = "virsh said no"
    scheduler.tick(at(2, 1), inline: true)
    run = last_run(vm)
    run.status.should eq("failed")
    run.reason.should eq("virsh said no")
    host.snapshot_error = nil
    scheduler.tick(at(2, 5), inline: true)
    host.snapshots("web01").should be_empty
    scheduler.tick(at(2, 12), inline: true)
    host.snapshots("web01").size.should eq(1)
  end

  it "forgets automatic marks for snapshots that are gone" do
    host = setup_scheduler
    vm = WebHttp.vm("web01")
    daily(vm, frequency: "off")
    Hotdish::Snapshots::Store.mark_auto(vm.id, "hd-20261101T080000Z")
    scheduler.tick(at(9), inline: true)
    Hotdish::Snapshots::Store.autos(vm.id).should be_empty
  end

  it "marks runs left running by a restart as failed" do
    setup_scheduler
    vm = WebHttp.vm("web01")
    Hotdish::Snapshots::Store.start_run(vm.id, at(2).to_unix, at(2).to_unix)
    Hotdish::Snapshots::Store.interrupted!
    last_run(vm).status.should eq("failed")
  end
end
