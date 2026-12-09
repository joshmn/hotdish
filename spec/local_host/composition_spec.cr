require "./support/harness"

describe "LocalHost capability ownership" do
  it "keeps reachability caches and mutable configuration separate for each host" do
    harness = SpecSupport::Harness.new
    first = harness.host
    second = Hotdish::LocalHost.new(2_i64, "second")
    harness.runner.on("virsh", "-c", "qemu:///system", "uri", stdout: "qemu:///system\n")
    first.online?.should be_true
    harness.runner.on("virsh", "-c", "qemu:///system", "uri", exit_code: 1)
    first.online?.should be_true
    second.online?.should be_false

    first.poll_interval = 20.milliseconds
    first.cloud_init_timeout = 4.minutes
    first.sudo = ["doas"]
    first.image_url_check = false
    second.poll_interval.should eq(3.seconds)
    second.cloud_init_timeout.should eq(30.minutes)
    second.sudo.should eq(["sudo", "-n"])
    second.image_url_check.should be_true
  end

  it "updates the owned sampler and probe when the adapter's proc root changes" do
    first = SpecSupport::Harness.new.host
    second = Hotdish::LocalHost.new(2_i64, "second")
    sampler = first.host_sampler
    probe = first.hardware_probe
    first.proc_root = "/first/proc"
    sampler.proc_root.should eq("/first/proc")
    probe.proc_root.should eq("/first/proc")
    first.host_sampler.should be(sampler)
    first.hardware_probe.should be(probe)
    second.host_sampler.proc_root.should eq("/proc")
    second.hardware_probe.proc_root.should eq("/proc")
  end

  it "invalidates the capacity cache when disk storage grows and keeps growth state local" do
    harness = SpecSupport::Harness.new(domain_state: "shut off")
    first = harness.host
    second = Hotdish::LocalHost.new(2_i64, "second")
    proc_root = File.join(harness.root, "proc")
    Dir.mkdir_p(proc_root)
    File.write(File.join(proc_root, "meminfo"), SpecSupport.fixture("local_host/proc_meminfo.txt"))
    first.proc_root = proc_root
    second.proc_root = proc_root
    Dir.mkdir_p(Hotdish::Paths.disks)
    disk = Hotdish::Paths.disk("hdl-t3")
    File.write(disk, "unchanged file metadata")
    modified = File.info(disk).modification_time
    harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: "hdl-t3\n")
    harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", stdout: SpecSupport.fixture("local_host/dominfo_shutoff.txt").gsub("hdl-t4", "hdl-t3"))
    harness.runner.on("df", stdout: "1B-blocks Avail\n100 50\n")
    harness.runner.on("nproc", stdout: "4\n")
    size = 8_i64 * 1024 * 1024 * 1024
    harness.runner.handle do |command, args, _|
      next unless command == "qemu-img"
      case args.first?
      when "info"
        SpecSupport::ScriptedRunner.result(%({"virtual-size":#{size},"format":"qcow2"}))
      when "resize"
        size = args.last.to_i64
        SpecSupport::ScriptedRunner.result
      end
    end
    first.capacity.disk_allocated_virtual_bytes.should eq(size)
    second.capacity.disk_allocated_virtual_bytes.should eq(size)
    initial = size
    first.grow_disk("hdl-t3", 16_i64)
    File.info(disk).modification_time.should eq(modified)
    first.growth_pending?("hdl-t3").should be_true
    second.growth_pending?("hdl-t3").should be_false
    first.capacity.disk_allocated_virtual_bytes.should eq(size)
    second.capacity.disk_allocated_virtual_bytes.should eq(initial)
    second.disk_inventory.invalidate(disk)
    second.capacity.disk_allocated_virtual_bytes.should eq(size)
  end
end
