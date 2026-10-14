require "../spec_helper"
require "xml"
require "yaml"
require "./support/harness"

private def events : Array(String)
  SpecSupport.fixture("local_host/virsh_events.txt").lines
end

private def stats(name : String) : Hotdish::HostTypes::DomainStats
  Hotdish::HostTypes::DomainStats.new(1_i64, name, Hotdish::HostTypes::DomainState::Running, 1.0, 2, 1024_i64, nil, 0_i64, 0_i64, 0_i64, 0_i64)
end

describe Hotdish::LocalHost::CrashWatch do
  it "only picks out guest panics and watchdog resets" do
    found = events.compact_map { |line| Hotdish::LocalHost::CrashWatch.parse(line) }
    found.should eq([{"web01", "panic"}, {"db-02", "watchdog"}])
  end

  it "remembers the latest crash per VM and adds it to the stats" do
    host = SpecSupport::Harness.new.host
    host.crash_watch.clock = -> { 1_700_000_000_i64 }
    events.each { |line| host.crash_watch.observe(line) }
    merged = host.with_crashes([stats("web01"), stats("db-02"), stats("quiet")])
    merged[0].crash_at.should eq(1_700_000_000)
    merged[0].crash_kind.should eq("panic")
    merged[1].crash_kind.should eq("watchdog")
    merged[2].crash_at.should be_nil
  end

  it "follows virsh event and keeps going" do
    watch = Hotdish::LocalHost::CrashWatch.new
    watch.command = "printf"
    watch.args = ["%s\\n", "2026-12-03 11:58:30.004+0000: event 'watchdog' for domain 'web09': reset"]
    watch.retry = 1.hour
    watch.start
    watch.start
    deadline = Time.instant + 3.seconds
    while watch.latest("web09").nil? && Time.instant < deadline
      sleep 10.milliseconds
    end
    watch.latest("web09").not_nil!.kind.should eq("watchdog")
  end

  it "uses the libvirt event stream with timestamps" do
    watch = Hotdish::LocalHost::CrashWatch.new
    watch.command.should eq("virsh")
    watch.args.should eq(["-c", "qemu:///system", "event", "--all", "--loop", "--timestamp"])
  end
end

describe "crash recovery on new VMs" do
  it "adds a pvpanic device, restart on crash and, when asked, the watchdog on arm64" do
    args = Hotdish::LocalHost::VirtInstall.args(SpecSupport::Builders.spec(arch: "arm64").copy_with(watchdog: true), "qemu", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--panic").not_nil! + 1].should eq("model=pvpanic")
    args[args.index("--events").not_nil! + 1].should eq("on_crash=restart")
    args[args.index("--watchdog").not_nil! + 1].should eq("i6300esb,action=reset")
  end

  it "uses the ISA panic device on amd64 and leaves the watchdog off by default" do
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm")
    args = Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--panic").not_nil! + 1].should eq("model=isa")
    args.should_not contain("--watchdog")
  end

  it "doesn't download the watchdog driver unless the watchdog is on" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec)[:user_data])
    data["write_files"].as_a.size.should eq(1)
    data["runcmd"].as_a.map(&.as_s).should eq(["systemctl start qemu-guest-agent", "systemctl enable --now fstrim.timer"])
  end

  it "sets Ubuntu up to use the watchdog in cloud-init when it's on" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(SpecSupport::Builders.spec.copy_with(watchdog: true))[:user_data])
    files = data["write_files"].as_a.to_h { |file| {file["path"].as_s, file} }
    files["/etc/systemd/system.conf.d/60-hotdish-watchdog.conf"]["content"].as_s.should eq("[Manager]\nRuntimeWatchdogSec=30s\nRebootWatchdogSec=2min\n")
    script = files["/usr/local/sbin/hotdish-watchdog"]
    script["permissions"].as_s.should eq("0755")
    script["content"].as_s.should start_with("#!/bin/sh\nmodprobe i6300esb")
    script["content"].as_s.should contain(%(apt-get install -y -q -o DPkg::Lock::Timeout=600 "linux-modules-extra-$(uname -r)" || true))
    script["content"].as_s.should contain(%(if [ "$os_id" = ubuntu ] && command -v apt-get >/dev/null 2>&1; then))
    script["content"].as_s.should end_with("exit 0\n")
    files["/etc/systemd/system/hotdish-watchdog.service"]["content"].as_s.should contain("ExecStart=/usr/local/sbin/hotdish-watchdog")
    data["runcmd"].as_a.map(&.as_s).should eq([
      "systemctl start qemu-guest-agent",
      "systemctl enable --now fstrim.timer",
      "systemctl daemon-reload",
      "systemctl enable hotdish-watchdog.service",
      "systemctl start hotdish-watchdog.service",
      "systemctl daemon-reexec",
    ])
  end
end

describe "crash recovery on older VMs" do
  old = SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")

  it "adds an ISA panic device and restart on crash for x86, and no watchdog" do
    document = XML.parse(Hotdish::LocalHost::Tuning.upgrade(old))
    document.xpath_node("/domain/on_crash").not_nil!.content.should eq("restart")
    document.xpath_node("/domain/devices/watchdog").should be_nil
    document.xpath_node("/domain/devices/panic").not_nil!["model"].should eq("isa")
    Hotdish::LocalHost::Tuning.features(old, nil).crash_recovery.should be_false
    Hotdish::LocalHost::Tuning.features(document.to_xml, nil).crash_recovery.should be_true
    Hotdish::LocalHost::Tuning.features(document.to_xml, old).pending_restart.should be_true
  end

  it "uses pvpanic for aarch64 and adds on_crash when it's missing" do
    arm = old.sub("<type arch='x86_64' machine='pc-q35-8.2'>hvm</type>", "<type arch='aarch64' machine='virt-8.2'>hvm</type>").sub("  <on_crash>destroy</on_crash>\n", "")
    document = XML.parse(Hotdish::LocalHost::Tuning.upgrade(arm))
    document.xpath_node("/domain/devices/panic").not_nil!["model"].should eq("pvpanic")
    document.xpath_nodes("/domain/on_crash").size.should eq(1)
    document.xpath_node("/domain/on_crash").not_nil!.content.should eq("restart")
  end

  it "doesn't add a second panic device" do
    once = Hotdish::LocalHost::Tuning.upgrade(old)
    twice = XML.parse(Hotdish::LocalHost::Tuning.upgrade(once))
    twice.xpath_nodes("/domain/devices/panic").size.should eq(1)
  end
end

describe "crash recovery without a watchdog" do
  it "counts a VM with a panic device and restart on crash as having crash recovery" do
    old = SpecSupport.fixture("local_host/dumpxml_tuning_old.xml")
    upgraded = Hotdish::LocalHost::Tuning.upgrade(old)
    upgraded.should_not contain("<watchdog")
    Hotdish::LocalHost::Tuning.features(upgraded, nil).crash_recovery.should be_true
  end
end
