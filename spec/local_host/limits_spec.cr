require "../spec_helper"
require "./support/harness"

private def some_limits : Hotdish::HostTypes::VmLimits
  Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, disk_write_mbps: 20, disk_read_iops: 2000, disk_write_iops: 500, net_in_mbit: 100, net_out_mbit: 50, net_in_burst_mb: 10, net_out_burst_mb: 0)
end

private def tune_calls(harness : SpecSupport::Harness) : Array(String)
  harness.runner.commands.select { |line| line.includes?("blkdeviotune") || line.includes?("domiftune") }
end

describe "Hotdish::LocalHost#set_vm_limits" do
  it "sets disk and network limits live and saved on a running VM" do
    harness = SpecSupport::Harness.new("running")
    harness.host.set_vm_limits("web01", "52:54:00:AA:BB:10", some_limits)
    tune_calls(harness).should eq([
      "virsh -c qemu:///system blkdeviotune web01 vda --read-bytes-sec 50000000 --write-bytes-sec 20000000 --read-iops-sec 2000 --write-iops-sec 500 --live --config",
      "virsh -c qemu:///system domiftune web01 52:54:00:aa:bb:10 --inbound 12207,0,9765 --outbound 6103 --live --config",
    ])
  end

  it "only saves them on a stopped VM" do
    harness = SpecSupport::Harness.new("shut off")
    harness.host.set_vm_limits("web01", "52:54:00:aa:bb:10", some_limits)
    tune_calls(harness).all?(&.ends_with?(" --config")).should be_true
    tune_calls(harness).none?(&.includes?("--live")).should be_true
  end

  it "clears every limit with zeros" do
    harness = SpecSupport::Harness.new("running")
    harness.host.set_vm_limits("web01", "52:54:00:aa:bb:10", Hotdish::HostTypes::VmLimits.new)
    tune_calls(harness).should eq([
      "virsh -c qemu:///system blkdeviotune web01 vda --read-bytes-sec 0 --write-bytes-sec 0 --read-iops-sec 0 --write-iops-sec 0 --live --config",
      "virsh -c qemu:///system domiftune web01 52:54:00:aa:bb:10 --inbound 0 --outbound 0 --live --config",
    ])
  end

  it "says plainly when the kernel can't shape traffic" do
    harness = SpecSupport::Harness.new("running")
    harness.runner.on("virsh", "-c", "qemu:///system", "domiftune", stderr: "error: Unable to set interface parameters\nerror: internal error: Child process (tc filter add dev vnet0 parent ffff: protocol all u32 match u32 0 0 police rate 6103kbps burst 6103kb mtu 64kb drop flowid :1) unexpected exit status 2: Error: Failed to load TC action module.\nWe have an error talking to the kernel", exit_code: 1)
    expect_raises(Hotdish::Host::Error, /couldn't set the network limits because its kernel is missing the traffic control modules/) do
      harness.host.set_vm_limits("web01", "52:54:00:aa:bb:10", some_limits)
    end
  end

  it "refuses a bad mac" do
    harness = SpecSupport::Harness.new("running")
    expect_raises(Hotdish::Host::Error, /isn't a valid MAC address/) { harness.host.set_vm_limits("web01", "nope", some_limits) }
  end

  it "converts Mbit/s to the KiB/s libvirt wants and MB bursts to KiB" do
    Hotdish::HostTypes::VmLimits.kib_per_second(100).should eq(12207)
    Hotdish::HostTypes::VmLimits.kib_per_second(1).should eq(122)
    Hotdish::HostTypes::VmLimits.kib_per_second(0).should eq(0)
    Hotdish::HostTypes::VmLimits.kib(10).should eq(9765)
    Hotdish::LocalHost::Tuning.shaping(50, 0).should eq("6103")
    Hotdish::LocalHost::Tuning.shaping(0, 10).should eq("0")
  end
end

describe "Hotdish::LocalHost#provision with limits" do
  it "applies the limits right after the VM is defined" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec.copy_with(limits: some_limits), harness.reporter)
    commands = harness.runner.commands
    install = commands.index!(&.starts_with?("virt-install"))
    tune = commands.index!(&.includes?("blkdeviotune"))
    (tune > install).should be_true
    commands.any?(&.includes?("domiftune web01 52:54:00:aa:bb:10")).should be_true
  end

  it "leaves VMs without limits alone" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    tune_calls(harness).should be_empty
  end
end
