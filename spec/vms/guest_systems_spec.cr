require "./support/all"
require "../../src/hotdish/vms/disks"
require "../../src/hotdish/vms/rescue_steps"
require "../../src/hotdish/vms/rescue"

class SystemDiskHost < VMSpec::StubHost
  def add_data_disk(name : String, disk : DataDisk) : DiskAttach
    DiskAttach.new("vdb", true)
  end

  def grow_data_disk(name : String, disk : DataDisk) : Bool
    true
  end

  def list_snapshots(name : String) : Array(SnapshotInfo)
    [] of SnapshotInfo
  end
end

private def vm_on(host : VMSpec::StubHost, image : String) : Hotdish::VMs::VM
  VMSpec.seed_pool
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = ?) WHERE id = ?", image, vm.id)
  host.execs.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

private def iso_vm(host : VMSpec::StubHost, system : String) : Hotdish::VMs::VM
  vm = vm_on(host, "iso")
  windows = system.starts_with?("windows")
  osinfo = Hotdish::VMs::IsoInstalls.system?(system).not_nil!.osinfo
  Hotdish.db.writer.exec("UPDATE vms SET username = '' WHERE id = ?", vm.id)
  Hotdish.db.writer.exec(
    "INSERT INTO vm_iso_installs (vm_id, iso_id, iso_name, firmware, windows, tpm, osinfo) VALUES (?, NULL, 'x.iso', 'uefi', ?, 0, ?)",
    vm.id, windows ? 1 : 0, osinfo
  )
  Hotdish::VMs::Repo.find!(vm.id)
end

private def steps : Hotdish::VMs::RescueSteps.class
  Hotdish::VMs::RescueSteps
end

private def disks : Hotdish::VMs::Disks.class
  Hotdish::VMs::Disks
end

describe "rescue steps for each system" do
  it "mounts partition 1 as ext4 on Ubuntu, with /boot on 16 for 24.04" do
    host = VMSpec.setup
    noble = steps.for(vm_on(host, "ubuntu-24.04"))
    noble.mount.should eq("sudo mount /dev/vdb1 /mnt")
    noble.filesystem.should eq("ext4")
    noble.check.should eq("sudo fsck -f /dev/vdb1")
    noble.selinux.should be_false
    noble.chroot_lines.should eq([
      "sudo mount /dev/vdb16 /mnt/boot",
      "sudo mount /dev/vdb15 /mnt/boot/efi",
      "for d in dev proc sys run; do sudo mount --bind /$d /mnt/$d; done",
      "sudo chroot /mnt",
    ])
  end

  it "has no separate /boot on Ubuntu 22.04 and Debian" do
    host = VMSpec.setup
    jammy = steps.for(vm_on(host, "ubuntu-22.04"))
    jammy.boot.should be_nil
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'debian-12')")
    debian = steps.for(Hotdish::VMs::Repo.find_by_name!("web01"))
    debian.system.should eq("Debian 12 (bookworm)")
    debian.mount.should eq("sudo mount /dev/vdb1 /mnt")
    debian.boot.should be_nil
    debian.efi.should eq("/dev/vdb15")
    debian.check.should eq("sudo fsck -f /dev/vdb1")
  end

  it "uses XFS tools, the separate /boot and SELinux relabeling on AlmaLinux and Rocky Linux" do
    host = VMSpec.setup
    vm = vm_on(host, "almalinux-9")
    {"almalinux-9", "almalinux-10", "rocky-9", "rocky-10"}.each do |image|
      Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = ?) WHERE id = ?", image, vm.id)
      found = steps.for(Hotdish::VMs::Repo.find!(vm.id))
      found.filesystem.should eq("xfs")
      found.mount.should eq("sudo mount /dev/vdb4 /mnt")
      found.check.should eq("sudo xfs_repair /dev/vdb4")
      found.lvm.should be_true
      found.selinux.should be_true
      found.chroot_lines.first(2).should eq(["sudo mount /dev/vdb3 /mnt/boot", "sudo mount /dev/vdb2 /mnt/boot/efi"])
    end
  end

  it "mounts the root Btrfs subvolume on Fedora" do
    host = VMSpec.setup
    fedora = steps.for(vm_on(host, "fedora-45"))
    fedora.filesystem.should eq("btrfs")
    fedora.mount.should eq("sudo mount -o subvol=root /dev/vdb3 /mnt")
    fedora.check.should eq("sudo btrfs check --readonly /dev/vdb3")
    fedora.selinux.should be_true
  end

  it "gives a Linux ISO install generic steps and a login of its own" do
    host = VMSpec.setup
    vm = iso_vm(host, "linux")
    found = steps.for(vm)
    found.known?.should be_false
    found.mount.should be_nil
    found.lvm.should be_true
    steps.refusal(vm).should be_nil
    steps.login(vm).should eq("rescue")
    Hotdish::VMs::Rescue.build_spec(vm, host, Hotdish::VMs::Images.find_by_name?("ubuntu-24.04").not_nil!, "pw").username.should eq("rescue")
  end

  it "refuses rescue for Windows and FreeBSD installs with a plain reason" do
    host = VMSpec.setup
    windows = iso_vm(host, "windows-11")
    steps.refusal(windows).not_nil!.should contain("runs Windows, and the rescue system is Linux")
    expect_raises(Hotdish::VMs::ValidationError, /runs Windows/) { Hotdish::VMs::Rescue.enter(windows, true, VMSpec.actor) }
    Hotdish::VMs::Rescue.find?(windows.id).should be_nil
    Hotdish.db.writer.exec("UPDATE vm_iso_installs SET windows = 0, osinfo = 'freebsd14.0'")
    steps.refusal(Hotdish::VMs::Repo.find!(windows.id)).not_nil!.should contain("runs FreeBSD")
  end
end

describe "format and mount for each system" do
  it "formats ext4 on Ubuntu, Debian and Fedora and XFS on AlmaLinux and Rocky Linux" do
    host = VMSpec.setup(SystemDiskHost.new)
    vm = vm_on(host, "ubuntu-24.04")
    {"ubuntu-24.04" => "ext4", "debian-13" => "ext4", "fedora-45" => "ext4", "almalinux-10" => "xfs", "rocky-9" => "xfs"}.each do |image, filesystem|
      Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = ?) WHERE id = ?", image, vm.id)
      disks.filesystem_for(Hotdish::VMs::Repo.find!(vm.id)).should eq(filesystem)
    end
    disks.format_steps("data", "xfs").should eq([
      "check that /dev/disk/by-id/virtio-data is empty, and stop if anything is on it",
      "make an XFS filesystem on it labeled data",
      "create /mnt/data",
      "add this line to /etc/fstab: LABEL=data /mnt/data xfs defaults,nofail 0 0",
      "mount it at /mnt/data",
    ])
  end

  it "runs mkfs.xfs on Rocky Linux and checks the tool is there first" do
    host = VMSpec.setup(SystemDiskHost.new)
    vm = vm_on(host, "rocky-9")
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    disks.format(vm, "data", VMSpec.actor)
    script = host.execs.last[2]
    script.should contain("fs=xfs")
    script.should contain("command -v mkfs.$fs")
    script.should contain("Install xfsprogs and try again")
    script.should contain(%(mkfs.xfs -q -L data "$dev"))
    script.should contain(%(echo "LABEL=data /mnt/data $fs defaults,nofail 0 $pass" >> /etc/fstab))
  end

  it "picks ext4 or XFS inside a Linux ISO install, but only with the guest agent answering" do
    host = VMSpec.setup(SystemDiskHost.new)
    vm = iso_vm(host, "linux")
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    disks.format_steps("data", disks.filesystem_for(vm))[1].should eq("make an ext4 filesystem on it labeled data (XFS if the VM has no ext4 tools)")
    host.agent_alive = false
    expect_raises(Hotdish::VMs::Error, /installed from an ISO, so Hot Dish can only format a disk inside it through the guest agent, and the agent isn't answering/) do
      disks.format(vm, "data", VMSpec.actor)
    end
    host.execs.should be_empty
    host.agent_alive = true
    disks.format(vm, "data", VMSpec.actor)
    script = host.execs.last[2]
    script.should contain("if command -v mkfs.ext4 >/dev/null 2>&1; then fs=ext4; elif command -v mkfs.xfs >/dev/null 2>&1; then fs=xfs")
    script.should contain(%([ "$(uname -s)" != Linux ]))
  end

  it "refuses to format inside Windows and FreeBSD installs" do
    host = VMSpec.setup(SystemDiskHost.new)
    vm = iso_vm(host, "windows-server-2022")
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /runs Windows, and Hot Dish only formats disks inside Linux. Set the disk up in Disk Management/) do
      disks.format(vm, "data", VMSpec.actor)
    end
    host.execs.should be_empty
    Hotdish.db.writer.exec("UPDATE vm_iso_installs SET windows = 0, osinfo = 'freebsd14.0'")
    disks.format_refusal(Hotdish::VMs::Repo.find!(vm.id)).not_nil!.should contain("runs FreeBSD")
  end

  it "grows the filesystem with the tool that matches it" do
    host = VMSpec.setup(SystemDiskHost.new)
    vm = vm_on(host, "almalinux-9")
    disks.add(vm, "data", 5_i64, VMSpec.actor)
    Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = 1 WHERE vm_id = ?", vm.id)
    disks.grow(vm, "data", 8_i64, VMSpec.actor).message.should eq("data is now 8 GB. The filesystem at /mnt/data grew with it.")
    script = host.execs.last[2]
    script.should contain("ext2|ext3|ext4) resize2fs \"$dev\"")
    script.should contain("xfs_growfs /mnt/data")
    script.should contain("btrfs filesystem resize max /mnt/data")
    host.agent_alive = false
    disks.grow(vm, "data", 9_i64, VMSpec.actor).message.should contain("run sudo xfs_growfs /mnt/data inside web01 after it starts")
  end
end
