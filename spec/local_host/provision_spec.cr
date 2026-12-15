require "../spec_helper"
require "yaml"
require "./support/harness"

private def virt_install_args(runner : SpecSupport::ScriptedRunner) : Array(String)
  runner.find("virt-install").not_nil!.args
end

describe Hotdish::LocalHost::VirtInstall do
  it "builds the exact arguments for qemu on arm64" do
    Hotdish::Paths.root = "/var/lib/hotdish"
    args = Hotdish::LocalHost::VirtInstall.args(SpecSupport::Builders.spec(arch: "arm64", virt_type: "qemu"), "qemu", "/var/lib/hotdish/host/disks/web01.qcow2", "/var/lib/hotdish/host/seeds/web01/seed.iso", "/var/lib/hotdish/host/console/web01.log")
    args.should eq([
      "--connect", "qemu:///system",
      "--name", "web01",
      "--memory", "2048",
      "--vcpus", "2",
      "--import",
      "--disk", "path=/var/lib/hotdish/host/disks/web01.qcow2,format=qcow2,bus=virtio,discard=unmap,detect_zeroes=unmap",
      "--controller", "type=scsi,model=virtio-scsi",
      "--disk", "path=/var/lib/hotdish/host/seeds/web01/seed.iso,device=cdrom,bus=scsi",
      "--osinfo", "ubuntu24.04",
      "--virt-type", "qemu",
      "--cpu", "max",
      "--boot", "uefi",
      "--network", "bridge=br0,mac=52:54:00:aa:bb:10,model=virtio",
      "--graphics", "vnc,listen=127.0.0.1",
      "--serial", "pty,log.file=/var/lib/hotdish/host/console/web01.log",
      "--channel", "unix,target.type=virtio,target.name=org.qemu.guest_agent.0",
      "--memballoon", "model=virtio,stats.period=5",
      "--rng", "/dev/urandom",
      "--xml", "./cputune/shares=200",
      "--panic", "model=pvpanic",
      "--events", "on_crash=restart",
      "--noautoconsole",
      "--autostart",
      "--xml", "./devices/memballoon/@freePageReporting=on",
    ])
  end

  it "leaves free page reporting off when the spec asks for it" do
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm").copy_with(return_memory: false)
    args = Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args.should_not contain("./devices/memballoon/@freePageReporting=on")
  end

  it "uses host-model for kvm and skips uefi on amd64" do
    args = Hotdish::LocalHost::VirtInstall.args(SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm"), "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--virt-type").not_nil! + 1].should eq("kvm")
    args[args.index("--cpu").not_nil! + 1].should eq("host-model")
    args.should_not contain("--boot")
  end

  it "uses host-passthrough for kvm when the spec asks for it" do
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm").copy_with(cpu_mode: "host-passthrough")
    args = Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--cpu").not_nil! + 1].should eq("host-passthrough")
  end

  it "uses max on qemu whatever cpu mode the spec asks for" do
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "qemu").copy_with(cpu_mode: "host-passthrough")
    args = Hotdish::LocalHost::VirtInstall.args(spec, "qemu", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--cpu").not_nil! + 1].should eq("max")
  end

  it "puts the seed disk on virtio-scsi so cloud kernels without ahci, like debian 12's, can read it" do
    args = Hotdish::LocalHost::VirtInstall.args(SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm"), "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args[args.index("--controller").not_nil! + 1].should eq("type=scsi,model=virtio-scsi")
    args.should contain("path=/s.iso,device=cdrom,bus=scsi")
  end

  it "adds uefi for aarch64 spelled either way" do
    Hotdish::LocalHost::VirtInstall.arm?("arm64").should be_true
    Hotdish::LocalHost::VirtInstall.arm?("aarch64").should be_true
    Hotdish::LocalHost::VirtInstall.arm?("amd64").should be_false
    Hotdish::LocalHost::VirtInstall.arm?("x86_64").should be_false
  end
end

describe "Hotdish::LocalHost#provision" do
  it "runs the full flow for a qemu arm64 host" do
    harness = SpecSupport::Harness.new
    spec = SpecSupport::Builders.spec(arch: "arm64", virt_type: "qemu")
    uuid = harness.host.provision(spec, harness.reporter)
    uuid.should eq("a0916f9c-947b-4d33-92ca-299ca7b9e78b")
    commands = harness.runner.commands
    commands.index { |c| c.starts_with?("qemu-img convert") }.not_nil!.should be < commands.index { |c| c.starts_with?("qemu-img resize") }.not_nil!
    commands.index { |c| c.starts_with?("qemu-img resize") }.not_nil!.should be < commands.index { |c| c.starts_with?("cloud-localds") }.not_nil!
    commands.index { |c| c.starts_with?("cloud-localds") }.not_nil!.should be < commands.index { |c| c.starts_with?("virt-install") }.not_nil!
    commands.index { |c| c.starts_with?("virt-install") }.not_nil!.should be < commands.index { |c| c.includes?("update-device") }.not_nil!
    commands.index { |c| c.includes?("update-device") }.not_nil!.should be < commands.index { |c| c.includes?("change-media") }.not_nil!
  end

  it "converts and resizes the base image to the vm disk" do
    harness = SpecSupport::Harness.new
    spec = SpecSupport::Builders.spec
    harness.host.provision(spec, harness.reporter)
    convert = harness.runner.find("qemu-img", "convert").not_nil!
    convert.args.should eq(["convert", "-O", "qcow2", spec.image.path, Hotdish::Paths.disk("web01")])
    harness.runner.find("qemu-img", "resize").not_nil!.args.should eq(["resize", Hotdish::Paths.disk("web01"), "20G"])
  end

  it "issues the exact virt-install arguments for qemu and arm64" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec(arch: "arm64", virt_type: "qemu"), harness.reporter)
    args = virt_install_args(harness.runner)
    args.should contain("qemu")
    args[args.index("--cpu").not_nil! + 1].should eq("max")
    args[args.index("--boot").not_nil! + 1].should eq("uefi")
    args.should contain("--noautoconsole")
    args.should contain("--autostart")
    args[args.index("--serial").not_nil! + 1].should eq("pty,log.file=#{Hotdish::Paths.console_log("web01")}")
    args.should_not contain("--cloud-init")
  end

  it "issues the exact virt-install arguments for kvm on amd64" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm"), harness.reporter)
    args = virt_install_args(harness.runner)
    args[args.index("--virt-type").not_nil! + 1].should eq("kvm")
    args[args.index("--cpu").not_nil! + 1].should eq("host-model")
    args.should_not contain("--boot")
  end

  it "attaches kept extra disks at their old targets with their serials and remounts the formatted ones" do
    harness = SpecSupport::Harness.new
    seen = {} of String => String
    harness.runner.handle do |command, args, _|
      next unless command == "cloud-localds"
      seen["user-data"] = File.read(File.join(File.dirname(args[1]), "user-data"))
      File.write(args[1], "iso")
      SpecSupport::ScriptedRunner.result
    end
    Dir.mkdir_p(Hotdish::Paths.disks)
    File.write(Hotdish::Paths.data_disk("web01", "data"), "x")
    File.write(Hotdish::Paths.data_disk("web01", "logs"), "x")
    disks = [
      Hotdish::HostTypes::DataDisk.new("data", 50_i64, "vdc", true),
      Hotdish::HostTypes::DataDisk.new("logs", 10_i64, "vdb", false),
    ]
    harness.host.provision(SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm").copy_with(data_disks: disks), harness.reporter)
    args = virt_install_args(harness.runner)
    disk_args = args.each_index.select { |index| args[index] == "--disk" }.map { |index| args[index + 1] }.to_a
    disk_args[0].should end_with(",target.dev=vda")
    disk_args.should contain("path=#{Hotdish::Paths.data_disk("web01", "data")},format=qcow2,bus=virtio,discard=unmap,target.dev=vdc,serial=data")
    disk_args.should contain("path=#{Hotdish::Paths.data_disk("web01", "logs")},format=qcow2,bus=virtio,discard=unmap,target.dev=vdb,serial=logs")
    runcmd = YAML.parse(seen["user-data"])["runcmd"].as_a
    mounts = runcmd.select { |entry| entry.as_a?.try { |list| list[0].as_s == "sh" } }
    mounts.size.should eq(1)
    script = mounts.first.as_a[2].as_s
    script.should contain("dev=/dev/disk/by-id/virtio-data")
    script.should contain("LABEL=data /mnt/data $fs defaults,nofail 0 $pass")
    script.should_not contain("logs")
  end

  it "refuses to provision when a kept extra disk is missing" do
    harness = SpecSupport::Harness.new
    disks = [Hotdish::HostTypes::DataDisk.new("data", 50_i64, "vdb", true)]
    expect_raises(Hotdish::Host::Error, /isn't on the host/) do
      harness.host.provision(SpecSupport::Builders.spec.copy_with(data_disks: disks), harness.reporter)
    end
    harness.runner.find("virt-install").should be_nil
  end

  it "refuses an unknown cpu mode before making a disk" do
    harness = SpecSupport::Harness.new
    spec = SpecSupport::Builders.spec(arch: "amd64", virt_type: "kvm").copy_with(cpu_mode: "host-modle")
    expect_raises(Hotdish::Host::Error, /the cpu mode is "host-modle"/) { harness.host.provision(spec, harness.reporter) }
    harness.runner.find("qemu-img").should be_nil
    harness.runner.find("virt-install").should be_nil
  end

  it "reads a provision spec without a cpu mode as host-model" do
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(SpecSupport::Builders.spec.to_json.sub(%(,"cpu_mode":"host-model"), ""))
    spec.cpu_mode.should eq("host-model")
  end

  it "resolves auto from /dev/kvm" do
    harness = SpecSupport::Harness.new
    harness.host.kvm_device = File.join(harness.root, "kvm")
    harness.host.resolve_virt_type("auto").should eq("qemu")
    File.write(harness.host.kvm_device, "")
    harness.host.resolve_virt_type("auto").should eq("kvm")
    harness.host.resolve_virt_type("qemu").should eq("qemu")
    expect_raises(Hotdish::Host::Error) { harness.host.resolve_virt_type("xen") }
  end

  it "derives the agent timeout from the virt type" do
    Hotdish::LocalHost.agent_timeout("kvm").should eq(5.minutes)
    Hotdish::LocalHost.agent_timeout("qemu").should eq(45.minutes)
  end

  it "writes the seed files with the rendered content and removes them after the eject" do
    harness = SpecSupport::Harness.new
    seen = {} of String => String
    harness.runner.handle do |command, args, _|
      next unless command == "cloud-localds"
      dir = File.dirname(args[1])
      %w[user-data meta-data network-config].each { |file| seen[file] = File.read(File.join(dir, file)) }
      File.write(args[1], "iso")
      SpecSupport::ScriptedRunner.result
    end
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    YAML.parse(seen["user-data"])["hostname"].as_s.should eq("web01")
    YAML.parse(seen["meta-data"])["local-hostname"].as_s.should eq("web01")
    YAML.parse(seen["network-config"])["ethernets"]["eth0"]["match"]["macaddress"].as_s.should eq("52:54:00:aa:bb:10")
    Dir.exists?(File.join(Hotdish::Paths.seeds, "web01")).should be_false
    cloud_localds = harness.runner.find("cloud-localds").not_nil!
    cloud_localds.args[0].should start_with("--network-config=")
    cloud_localds.args[1].should end_with("seed.iso")
  end

  it "keeps the seed disk when the eject fails" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", "-c", "qemu:///system", "change-media", stderr: "error: nope", exit_code: 1)
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    File.exists?(File.join(Hotdish::Paths.seeds, "web01", "seed.iso")).should be_true
    harness.reporter.lines.any?(&.includes?("leaving it attached")).should be_true
  end

  it "keeps the seed disk when it can't read the vm's disks" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", "-c", "qemu:///system", "domblklist", stderr: "error: timed out", exit_code: 1)
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    File.exists?(File.join(Hotdish::Paths.seeds, "web01", "seed.iso")).should be_true
    harness.reporter.lines.any?(&.includes?("leaving the seed disk attached")).should be_true
    harness.reporter.lines.none?(&.includes?("seed disk detached")).should be_true
  end

  it "ejects the cdrom target from the domain" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    harness.runner.find("virsh", "-c", "qemu:///system", "change-media").not_nil!.args.should eq(["-c", "qemu:///system", "change-media", "web01", "sda", "--eject", "--config", "--live", "--force"])
  end

  it "applies the clean-traffic filter for the assigned address" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    update = harness.runner.find("virsh", "-c", "qemu:///system", "update-device").not_nil!
    update.args.should eq(["-c", "qemu:///system", "update-device", "web01", "/dev/stdin", "--config", "--live"])
    xml = XML.parse(update.input.not_nil!)
    xml.xpath_node("/interface/address").should_not be_nil
    xml.xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
    xml.xpath_node("/interface/filterref/parameter").not_nil!["value"].should eq("10.77.0.10")
  end

  it "runs the startup scripts in order, writes them 0700 and deletes them" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["/bin/bash /root/hotdish-startup-1.sh"] = {0, "baseline ok\n", ""}
    harness.agent.exec_results["/bin/bash /root/hotdish-startup-2.sh"] = {0, "custom ok\n", "warn\n"}
    scripts = [Hotdish::HostTypes::StartupScript.new("baseline", "#!/bin/bash\necho one\n"), Hotdish::HostTypes::StartupScript.new("mine", "#!/bin/bash\necho two\n")]
    harness.host.provision(SpecSupport::Builders.spec(scripts: scripts), harness.reporter)
    harness.agent.written["/root/hotdish-startup-1.sh"].should eq("#!/bin/bash\necho one\n")
    harness.agent.written["/root/hotdish-startup-2.sh"].should eq("#!/bin/bash\necho two\n")
    argvs = harness.agent.exec_argvs
    argvs.should contain(["chmod", "0700", "/root/hotdish-startup-1.sh"])
    one = argvs.index(["/bin/bash", "/root/hotdish-startup-1.sh"]).not_nil!
    two = argvs.index(["/bin/bash", "/root/hotdish-startup-2.sh"]).not_nil!
    one.should be < two
    argvs.last.should eq(["rm", "-f", "/root/hotdish-startup-1.sh", "/root/hotdish-startup-2.sh"])
    harness.reporter.lines.should contain("baseline ok")
    harness.reporter.lines.should contain("warn")
  end

  it "installs tailscale and passes the key only through redaction" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["tailscale up --auth-key=file:/root/.hotdish-ts-key --hostname=web01"] = {0, "Success tskey-auth-xyz\n", ""}
    harness.host.provision(SpecSupport::Builders.spec(tailscale_key: "tskey-auth-xyz"), harness.reporter)
    argvs = harness.agent.exec_argvs
    argvs.should contain(["curl", "-fsSL", "https://tailscale.com/install.sh", "-o", "/root/ts.sh"])
    argvs.should contain(["sh", "/root/ts.sh"])
    argvs.should contain(["tailscale", "up", "--auth-key=file:/root/.hotdish-ts-key", "--hostname=web01"])
    argvs.last.should eq(["rm", "-f", "/root/ts.sh", "/root/.hotdish-ts-key"])
    harness.agent.written["/root/.hotdish-ts-key"].should eq("tskey-auth-xyz")
    harness.runner.calls.none? { |call| call.args.join(" ").includes?("tskey-auth-xyz") }.should be_true
    harness.runner.agent_calls.none? { |call| call.input.not_nil!.includes?("tskey-auth-xyz") }.should be_true
    harness.reporter.lines.none?(&.includes?("tskey-auth-xyz")).should be_true
  end

  it "skips tailscale without a key" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec(tailscale_key: nil), harness.reporter)
    harness.agent.exec_argvs.none? { |argv| argv.first == "tailscale" }.should be_true
    harness.reporter.lines.any?(&.includes?("skipping Tailscale")).should be_true
  end

  it "fails when a startup script fails but still cleans up the guest" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["/bin/bash /root/hotdish-startup-1.sh"] = {3, "", "no network\n"}
    scripts = [Hotdish::HostTypes::StartupScript.new("baseline", "exit 3")]
    expect_raises(Hotdish::Host::Error, /exit code 3/) { harness.host.provision(SpecSupport::Builders.spec(scripts: scripts), harness.reporter) }
    harness.agent.exec_argvs.last.should eq(["rm", "-f", "/root/hotdish-startup-1.sh"])
  end

  it "waits for the unlock to finish before asking cloud-init anything on systems that lock the agent" do
    harness = SpecSupport::Harness.new
    spec = SpecSupport::Builders.spec
    spec = spec.copy_with(image: spec.image.copy_with(unlock_guest_agent: true))
    harness.host.provision(spec, harness.reporter)
    argvs = harness.agent.exec_argvs
    probe = argvs.index(["test", "-e", "/run/hotdish-qga-ready"]).not_nil!
    probe.should be < argvs.index(["cloud-init", "status", "--wait"]).not_nil!
  end

  it "keeps waiting while the agent answers but the unlock hasn't finished" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["test -e /run/hotdish-qga-ready"] = {1, "", ""}
    harness.host.cloud_init_timeout = 20.milliseconds
    spec = SpecSupport::Builders.spec
    spec = spec.copy_with(image: spec.image.copy_with(unlock_guest_agent: true))
    expect_raises(Hotdish::Host::Error, /won't run commands yet/) { harness.host.provision(spec, harness.reporter) }
    harness.agent.exec_argvs.should_not contain(["cloud-init", "status", "--wait"])
  end

  it "fails when cloud-init reports an error" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["cloud-init status --wait"] = {1, "status: error\n", ""}
    expect_raises(Hotdish::Host::Error, /cloud-init failed/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
  end

  it "carries on when cloud-init finishes with recoverable errors" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["cloud-init status --wait"] = {2, "status: degraded done\n", ""}
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    harness.reporter.lines.any?(&.includes?("recoverable")).should be_true
  end

  it "gives up waiting for the agent" do
    harness = SpecSupport::Harness.new
    harness.runner.agent_failure("error: Guest agent is not responding: QEMU guest agent is not connected")
    harness.host.agent_wait_override = 40.milliseconds
    expect_raises(Hotdish::Host::AgentUnavailable, /didn't answer/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    harness.reporter.lines.any?(&.includes?("still waiting for the guest agent")).should be_true
  end

  it "starts the domain again if it went off while waiting" do
    harness = SpecSupport::Harness.new(domain_state: "shut off")
    pings = 0
    harness.runner.handle do |command, args, input|
      next unless command == "virsh" && args[0]? == "-q" && input.not_nil!.includes?("guest-ping")
      pings += 1
      pings < 3 ? SpecSupport::ScriptedRunner.result("", "error: Guest agent is not responding: QEMU guest agent is not connected", 0) : SpecSupport::ScriptedRunner.result("virsh # x\n{\"return\":{}}\nvirsh # quit\n")
    end
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    harness.runner.ran?("virsh", "-c", "qemu:///system", "start", "web01").should be_true
    harness.reporter.lines.any?(&.includes?("starting it again")).should be_true
  end

  it "stops when cancelled between phases" do
    harness = SpecSupport::Harness.new
    harness.reporter.cancelled = true
    expect_raises(Hotdish::Jobs::Cancelled) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    harness.runner.ran?("virt-install").should be_false
  end

  it "reports a phase for each step" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    phases = harness.reporter.updates.map(&.phase)
    phases.should contain("preparing disk")
    phases.should contain("writing the cloud-init settings")
    phases.should contain("waiting for guest agent")
    phases.should contain("waiting for cloud-init")
  end

  it "refuses to overwrite an existing disk" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.disks)
    File.write(Hotdish::Paths.disk("web01"), "x")
    expect_raises(Hotdish::Host::Error, /already exists/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    harness.runner.ran?("qemu-img").should be_false
  end

  it "fails when virt-install fails and removes the seed files" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virt-install", [] of String, stderr: "ERROR    Unknown OS name 'nope'", exit_code: 1)
    expect_raises(Hotdish::Shell::Error, /Unknown OS name/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    Dir.exists?(File.join(Hotdish::Paths.seeds, "web01")).should be_false
  end

  it "removes the disk it made when virt-install fails and left no domain behind" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virt-install", [] of String, stderr: "ERROR    something broke", exit_code: 1)
    expect_raises(Hotdish::Shell::Error, /something broke/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    File.exists?(Hotdish::Paths.disk("web01")).should be_false
  end

  it "keeps the disk when virt-install fails but the domain got defined" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virt-install", [] of String, stderr: "ERROR    couldn't start", exit_code: 1)
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "dominfo" && harness.runner.ran?("virt-install")
      SpecSupport::ScriptedRunner.result(SpecSupport.fixture("local_host/dominfo_running.txt"))
    end
    expect_raises(Hotdish::Shell::Error, /couldn't start/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    File.exists?(Hotdish::Paths.disk("web01")).should be_true
  end

  it "refuses an existing domain before touching the disk or the seed dir" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "web01", stdout: SpecSupport.fixture("local_host/dominfo_running.txt"))
    expect_raises(Hotdish::Host::Error, /already has a VM named web01/) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    harness.runner.ran?("qemu-img").should be_false
    harness.runner.ran?("virt-install").should be_false
    Dir.exists?(Hotdish::Paths.seeds).should be_false
    Dir.exists?(Hotdish::Paths.disks).should be_false
  end

  it "makes the seed directories traversable for libvirt" do
    harness = SpecSupport::Harness.new
    LibC.umask(0o077)
    modes = [] of Int32
    harness.runner.handle do |command, args, _|
      next unless command == "virt-install"
      modes << (File.info(Hotdish::Paths.seeds).permissions.value & 0o777)
      modes << (File.info(File.join(Hotdish::Paths.seeds, "web01")).permissions.value & 0o777)
      SpecSupport::ScriptedRunner.result
    end
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    LibC.umask(0o022)
    modes.should eq([0o711, 0o711])
  end

  it "validates the spec before doing any work" do
    harness = SpecSupport::Harness.new
    expect_raises(Hotdish::LocalHost::CloudInit::Error) { harness.host.provision(SpecSupport::Builders.spec(name: "Bad Name"), harness.reporter) }
    harness.runner.ran?("qemu-img").should be_false
  end

  it "puts explicit timeouts on the long commands" do
    harness = SpecSupport::Harness.new
    harness.host.provision(SpecSupport::Builders.spec, harness.reporter)
    harness.runner.find("qemu-img", "convert").not_nil!.timeout.should eq(30.minutes)
    harness.runner.find("virt-install").not_nil!.timeout.should eq(10.minutes)
    harness.runner.find("virsh", "-c", "qemu:///system", "domuuid").not_nil!.timeout.should eq(10.seconds)
  end

  it "keeps autostart on success and turns it off when provisioning fails" do
    ok = SpecSupport::Harness.new
    ok.host.provision(SpecSupport::Builders.spec, ok.reporter)
    ok.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "web01").should be_true
    ok.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "--disable").should be_false

    bad = SpecSupport::Harness.new
    bad.agent.exec_results["cloud-init status --wait"] = {1, "status: error\n", ""}
    expect_raises(Hotdish::Host::Error) { bad.host.provision(SpecSupport::Builders.spec, bad.reporter) }
    bad.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "--disable", "web01").should be_true
    bad.runner.ran?("virsh", "-c", "qemu:///system", "autostart", "web01").should be_false
  end

  it "wraps long guest steps in timeout with a kill-after" do
    harness = SpecSupport::Harness.new
    scripts = [Hotdish::HostTypes::StartupScript.new("baseline", "echo hi")]
    harness.host.provision(SpecSupport::Builders.spec(scripts: scripts), harness.reporter)
    wrapped = harness.agent.raw_argvs.select { |argv| argv.first == "timeout" }
    wrapped.map { |argv| argv[0, 3] }.should contain(["timeout", "--kill-after=10", "1800"])
    wrapped.any? { |argv| argv[3..] == ["/bin/bash", "/root/hotdish-startup-1.sh"] }.should be_true
  end

  it "treats a guest timeout exit as a failure" do
    harness = SpecSupport::Harness.new
    harness.agent.exec_results["/bin/bash /root/hotdish-startup-1.sh"] = {124, "", ""}
    scripts = [Hotdish::HostTypes::StartupScript.new("slow", "sleep 9999")]
    expect_raises(Hotdish::Host::Error, /timed out/) { harness.host.provision(SpecSupport::Builders.spec(scripts: scripts), harness.reporter) }
  end

  it "stops waiting for the agent when the job is cancelled" do
    harness = SpecSupport::Harness.new
    pings = 0
    harness.runner.handle do |command, args, input|
      next unless command == "virsh" && args[0]? == "-q" && input.not_nil!.includes?("guest-ping")
      pings += 1
      harness.reporter.cancelled = true if pings >= 2
      SpecSupport::ScriptedRunner.result("", "error: Guest agent is not responding: QEMU guest agent is not connected", 0)
    end
    expect_raises(Hotdish::Jobs::Cancelled) { harness.host.provision(SpecSupport::Builders.spec, harness.reporter) }
    pings.should eq(2)
  end
end
