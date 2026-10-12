require "./support/all"
require "../../src/hotdish/vms/disks"

class DiskHost < VMSpec::StubHost
  getter added = [] of {String, Hotdish::HostTypes::DataDisk}
  getter grown_disks = [] of {String, Hotdish::HostTypes::DataDisk}
  getter removed_disks = [] of {String, String}
  property live : Bool = true
  property snapshot_names = [] of String

  def add_data_disk(name : String, disk : DataDisk) : DiskAttach
    @added << {name, disk}
    DiskAttach.new("vd#{('b'.ord + @added.size - 1).chr}", live && domain(name).try(&.state.up?) == true)
  end

  def grow_data_disk(name : String, disk : DataDisk) : Bool
    @grown_disks << {name, disk}
    domain(name).try(&.state.up?) == true
  end

  def remove_data_disk(name : String, disk : DataDisk) : Nil
    @removed_disks << {name, disk.name}
  end

  def list_snapshots(name : String) : Array(SnapshotInfo)
    snapshot_names.map { |snapshot| SnapshotInfo.new(snapshot, "", 0_i64, "running", 0_i64) }
  end
end

private def disk_vm(host : DiskHost) : Hotdish::VMs::VM
  VMSpec.seed_pool
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false), VMSpec.actor)
  VMSpec.wait_idle
  host.calls.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def disks : Hotdish::VMs::Disks.class
  Hotdish::VMs::Disks
end

private def audits(action : String, result : String = "ok") : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ? AND result = ?", action, result).as(Int64)
end

describe Hotdish::VMs::Disks do
  it "adds a disk to a running vm right away and says where it shows up" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    outcome = disks.add(vm, " Data ", 50_i64, VMSpec.actor)
    host.added.should eq([{"web01", Hotdish::HostTypes::DataDisk.new("data", 50_i64)}])
    outcome.disk.target.should eq("vdb")
    outcome.disk.pending_start.should be_false
    outcome.message.should eq("Added data (50 GB). Inside web01 it's /dev/disk/by-id/virtio-data, and it usually shows up as /dev/vdb too.")
    disks.total_gb(vm.id).should eq(50)
    disks.totals.should eq({vm.id => 50_i64})
    audits("vm.disk_add").should eq(1)
  end

  it "makes the next backup a full one after adding, growing or removing a disk" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    Hotdish::Backups::ChainReset.at(vm.id).should be_nil
    disks.add(vm, "data", 10_i64, VMSpec.actor)
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("extra disk added")
    disks.grow(vm, "data", 20_i64, VMSpec.actor)
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("extra disk grown")
    disks.remove(vm, "data", "data", VMSpec.actor)
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("extra disk removed")
  end

  it "won't change disks while the vm is moving" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, source_host_id, target_host_id, state) VALUES (?, ?, ?, ?, 'running')", vm.id, vm.name, vm.host_id, vm.host_id)
    expect_raises(Hotdish::VMs::Error, /moving to another host/) { disks.add(vm, "data", 10_i64, VMSpec.actor) }
    host.added.should be_empty
  end

  it "waits for the next start when the vm can't take the disk while running" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    host.live = false
    outcome = disks.add(vm, "logs", 10_i64, VMSpec.actor)
    outcome.disk.pending_start.should be_true
    outcome.message.should contain("shows up the next time Hot Dish starts web01")
    host.add_domain("web01", Hotdish::HostTypes::DomainState::ShutOff)
    Hotdish::VMs::Service.start(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    disks.find?(vm.id, "logs").not_nil!.pending_start.should be_false
  end

  it "refuses bad names, sizes, duplicates and full hosts" do
    host = VMSpec.setup(DiskHost.new(disk_total: 100_i64 * 1024 * 1024 * 1024))
    vm = disk_vm(host)
    expect_raises(Hotdish::VMs::ValidationError, /1 to 12 lowercase letters/) { disks.add(vm, "my-disk", 10_i64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /1 to 12 lowercase letters/) { disks.add(vm, "1data", 10_i64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /give the disk a size/) { disks.add(vm, "data", nil, VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /disks run from 1 to/) { disks.add(vm, "data", 0_i64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::CapacityError, /not enough disk/) { disks.add(vm, "data", 500_i64, VMSpec.actor) }
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /already has a disk called data/) { disks.add(vm, "data", 5_i64, VMSpec.actor) }
    host.added.size.should eq(1)
    audits("vm.disk_add", "failed").should eq(6)
  end

  it "won't change disks while snapshots exist or while in rescue" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    host.snapshot_names = ["hd-20261201T120000Z"]
    expect_raises(Hotdish::VMs::Error, "delete web01's snapshots first, then add a disk") { disks.add(vm, "logs", 5_i64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, "delete web01's snapshots first, then grow a disk") { disks.grow(vm, "data", 10_i64, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, "delete web01's snapshots first, then remove a disk") { disks.remove(vm, "data", "data", VMSpec.actor) }
    host.snapshot_names.clear
    Hotdish.db.writer.exec("INSERT INTO vm_rescues (vm_id, phase, password, started_by) VALUES (?, 'ready', 'x', 'josh')", vm.id)
    expect_raises(Hotdish::VMs::Error, "web01 is in rescue mode. Leave rescue mode first") { disks.add(Hotdish::VMs::Repo.find!(vm.id), "logs", 5_i64, VMSpec.actor) }
  end

  it "grows a disk and its filesystem when Hot Dish formatted it" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /can only grow/) { disks.grow(vm, "data", 4_i64, VMSpec.actor) }
    plain = disks.grow(vm, "data", 8_i64, VMSpec.actor)
    plain.message.should eq("data is now 8 GB. Grow the filesystem on it from inside web01.")
    host.execs.should be_empty
    Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = 1 WHERE vm_id = ?", vm.id)
    grown = disks.grow(vm, "data", 12_i64, VMSpec.actor)
    host.grown_disks.last.should eq({"web01", Hotdish::HostTypes::DataDisk.new("data", 12_i64, "vdb")})
    host.execs.last[0, 2].should eq(["/bin/sh", "-c"])
    host.execs.last[2].should contain("ext2|ext3|ext4) resize2fs \"$dev\"")
    grown.message.should eq("data is now 12 GB. The filesystem at /mnt/data grew with it.")
    disks.find?(vm.id, "data").not_nil!.size_gb.should eq(12)
    host.add_domain("web01", Hotdish::HostTypes::DomainState::ShutOff)
    later = disks.grow(vm, "data", 14_i64, VMSpec.actor)
    later.message.should contain("run sudo resize2fs /dev/disk/by-id/virtio-data inside web01 after it starts")
  end

  it "formats and mounts by label, saying what it does, and only on an empty disk" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    disks.format_steps("data").should eq([
      "check that /dev/disk/by-id/virtio-data is empty, and stop if anything is on it",
      "make an ext4 filesystem on it labeled data",
      "create /mnt/data",
      "add this line to /etc/fstab: LABEL=data /mnt/data ext4 defaults,nofail 0 2",
      "mount it at /mnt/data",
    ])
    host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(4, "", "the disk already has something on it, so it was left alone\n") }
    expect_raises(Hotdish::VMs::Error, "couldn't format data: the disk already has something on it, so it was left alone") { disks.format(vm, "data", VMSpec.actor) }
    disks.find?(vm.id, "data").not_nil!.formatted.should be_false
    host.exec_handler = nil
    outcome = disks.format(vm, "data", VMSpec.actor)
    script = host.execs.last
    script[0, 2].should eq(["/bin/sh", "-c"])
    script[2].should contain("mkfs.ext4 -q -L data \"$dev\"")
    script[2].should contain("dev=/dev/disk/by-id/virtio-data")
    script[2].should contain("fs=ext4")
    script[2].should contain(%(echo "LABEL=data /mnt/data $fs defaults,nofail 0 $pass" >> /etc/fstab))
    script[2].should contain("blkid -p")
    outcome.message.should eq("Formatted data and mounted it at /mnt/data. It mounts there on every boot.")
    disks.find?(vm.id, "data").not_nil!.formatted.should be_true
    expect_raises(Hotdish::VMs::ValidationError, /already formatted/) { disks.format(vm, "data", VMSpec.actor) }
    host.agent_alive = false
    disks.add(vm, "logs", 5_i64, VMSpec.actor)
    expect_raises(Hotdish::VMs::Error, /guest agent answering/) { disks.format(vm, "logs", VMSpec.actor) }
  end

  it "needs the typed name to remove, unmounts a disk it formatted and forgets it" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = 1 WHERE vm_id = ?", vm.id)
    expect_raises(Hotdish::VMs::ValidationError, "type data to confirm removing the disk") { disks.remove(vm, "data", "nope", VMSpec.actor) }
    expect_raises(Hotdish::VMs::NotFoundError, /no disk called logs/) { disks.remove(vm, "logs", "logs", VMSpec.actor) }
    host.exec_handler = ->(argv : Array(String)) { Hotdish::HostTypes::ExecResult.new(6, "", "/mnt/data is in use\n") }
    expect_raises(Hotdish::VMs::Error, /couldn't unmount data inside web01: \/mnt\/data is in use/) { disks.remove(vm, "data", "data", VMSpec.actor) }
    host.removed_disks.should be_empty
    host.exec_handler = nil
    disks.remove(vm, "data", "data", VMSpec.actor)
    host.execs.last[2].should contain("sed -i '\\#^LABEL=data /mnt/data #d' /etc/fstab")
    host.removed_disks.should eq([{"web01", "data"}])
    disks.list(vm.id).should be_empty
    audits("vm.disk_remove").should eq(1)
  end

  it "counts extra disks in the vm's size and goes with the vm" do
    host = VMSpec.setup(DiskHost.new)
    vm = disk_vm(host)
    disks.add(vm, "data", 30_i64, VMSpec.actor)
    disks.add(vm, "logs", 10_i64, VMSpec.actor)
    disks.list(vm.id).map(&.name).should eq(["data", "logs"])
    disks.total_gb(vm.id).should eq(40)
    Hotdish.db.writer.exec("DELETE FROM ips WHERE vm_id = ?", vm.id)
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm.id)
    disks.list(vm.id).should be_empty
  end
end
