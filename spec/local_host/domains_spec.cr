require "../spec_helper"
require "./support/harness"

private def fx(name : String) : String
  SpecSupport.fixture("local_host/#{name}")
end

private def host_args(*rest : String) : Array(String)
  ["-c", "qemu:///system"] + rest.to_a
end

describe "Hotdish::LocalHost domains" do
  describe "#list_domains and #domain" do
    it "builds infos from dominfo and domiflist" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: fx("list_all_name.txt"))
      harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "hdl-t3", stdout: fx("dominfo_running.txt"))
      harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "hdl-t4", stdout: fx("dominfo_shutoff.txt"))
      harness.runner.on("virsh", "-c", "qemu:///system", "domiflist", "hdl-t3", stdout: fx("domiflist_running.txt"))
      harness.runner.on("virsh", "-c", "qemu:///system", "domiflist", "hdl-t4", stdout: fx("domiflist_shutoff.txt"))
      domains = harness.host.list_domains
      domains.map(&.name).should eq(["hdl-t3", "hdl-t4"])
      domains[0].state.should eq(Hotdish::HostTypes::DomainState::Running)
      domains[0].macs.should eq(["52:54:00:aa:bb:03"])
      domains[1].state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      domains[1].vcpus.should eq(1)
      domains[1].autostart.should be_true
    end

    it "returns nil for a missing domain and skips it in the list" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "ghost", stderr: "error: failed to get domain 'ghost'", exit_code: 1)
      harness.host.domain("ghost").should be_nil
      expect_raises(Hotdish::Host::NotFound) { harness.host.adopt_info("ghost") }
    end

    it "raises on other virsh errors" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", stderr: "error: failed to connect to the hypervisor", exit_code: 1)
      expect_raises(Hotdish::Host::Error, /failed to connect/) { harness.host.domain("web01") }
    end
  end

  describe "#online?" do
    it "checks virsh once and caches for a few seconds" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", "-c", "qemu:///system", "uri", stdout: "qemu:///system\n")
      harness.host.online?.should be_true
      harness.host.online?.should be_true
      harness.runner.calls.count { |call| call.args.includes?("uri") }.should eq(1)
    end

    it "is false when virsh cannot connect" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", "-c", "qemu:///system", "uri", stderr: "error: failed to connect", exit_code: 1)
      harness.host.online?.should be_false
    end
  end

  describe "#power" do
    it "maps actions to virsh verbs" do
      harness = SpecSupport::Harness.new
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::Start)
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::Shutdown)
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::Reboot)
      harness.runner.ran?("virsh", host_args("start", "web01")).should be_true
      harness.runner.ran?("virsh", host_args("shutdown", "web01")).should be_true
      harness.runner.ran?("virsh", host_args("destroy", "web01")).should be_true
      harness.runner.ran?("virsh", host_args("reboot", "web01")).should be_true
    end

    it "treats start on a running domain and stop on a stopped one as done" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("start"), stderr: "error: Requested operation is not valid: Domain is already active", exit_code: 1)
      harness.runner.on("virsh", host_args("destroy"), stderr: "error: Requested operation is not valid: domain is not running", exit_code: 1)
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::Start)
      harness.host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    end

    it "raises for other failures" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("start"), stderr: "error: failed to get domain 'web01'", exit_code: 1)
      expect_raises(Hotdish::Host::NotFound) { harness.host.power("web01", Hotdish::HostTypes::PowerAction::Start) }
    end
  end

  describe "#set_resources" do
    it "raises vcpus by setting the maximum first" do
      harness = SpecSupport::Harness.new
      stub_inactive_xml(harness)
      harness.host.set_resources("web01", 4, nil)
      calls = harness.runner.commands.select(&.includes?("setvcpus"))
      calls.should eq(["virsh -c qemu:///system setvcpus web01 4 --config --maximum", "virsh -c qemu:///system setvcpus web01 4 --config"])
    end

    it "lowers vcpus by setting the current count first" do
      harness = SpecSupport::Harness.new
      stub_inactive_xml(harness)
      harness.host.set_resources("web01", 1, nil)
      harness.runner.commands.select(&.includes?("setvcpus")).should eq(["virsh -c qemu:///system setvcpus web01 1 --config", "virsh -c qemu:///system setvcpus web01 1 --config --maximum"])
    end

    it "sets memory in kib, raising the maximum first" do
      harness = SpecSupport::Harness.new
      stub_inactive_xml(harness)
      harness.host.set_resources("web01", nil, 4096_i64)
      harness.runner.commands.select { |c| c.includes?("setmem") || c.includes?("setmaxmem") }.should eq(["virsh -c qemu:///system setmaxmem web01 4194304 --config", "virsh -c qemu:///system setmem web01 4194304 --config"])
    end

    it "lowers memory current first" do
      harness = SpecSupport::Harness.new
      stub_inactive_xml(harness)
      harness.host.set_resources("web01", nil, 1024_i64)
      harness.runner.commands.select { |c| c.includes?("setmem") || c.includes?("setmaxmem") }.should eq(["virsh -c qemu:///system setmem web01 1048576 --config", "virsh -c qemu:///system setmaxmem web01 1048576 --config"])
    end

    it "does nothing when nothing is asked" do
      harness = SpecSupport::Harness.new
      harness.host.set_resources("web01", nil, nil)
      harness.runner.calls.should be_empty
    end

    it "rejects zero vcpus" do
      harness = SpecSupport::Harness.new
      expect_raises(Hotdish::Host::Error) { harness.host.set_resources("web01", 0, nil) }
    end
  end

  describe "#grow_disk" do
    it "uses blockresize with the target device when the vm is running" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      path = Hotdish::Paths.disk("hdl-t3")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(path, "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.runner.on("virsh", host_args("domblklist", "hdl-t3"), stdout: fx("domblklist_details.txt").gsub("/var/lib/hdlab/disks/hdl-t3.qcow2", path))
      harness.host.grow_disk("hdl-t3", 16_i64)
      call = harness.runner.find("virsh", host_args("blockresize")).not_nil!
      call.args.should eq(host_args("blockresize", "hdl-t3", "vda", (16 * 1024 * 1024).to_s))
      harness.runner.ran?("qemu-img", "resize").should be_false
      harness.runner.find("qemu-img", "info").not_nil!.args.should eq(["info", "--output=json", "--force-share", path])
    end

    it "uses qemu-img resize when the vm is stopped" do
      harness = SpecSupport::Harness.new(domain_state: "shut off")
      path = Hotdish::Paths.disk("hdl-t3")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(path, "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.host.grow_disk("hdl-t3", 16_i64)
      harness.runner.find("qemu-img", "resize").not_nil!.args.should eq(["resize", path, (16_i64 * 1024 * 1024 * 1024).to_s])
      harness.runner.ran?("virsh", host_args("blockresize")).should be_false
    end

    it "hands a stopped vm's disk files back to hotdish before reading or resizing them" do
      harness = SpecSupport::Harness.new(domain_state: "shut off")
      path = Hotdish::Paths.disk("hdl-t3")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(path, "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      Hotdish::DiskOwner.uid = "someone-else"
      begin
        harness.host.grow_disk("hdl-t3", 16_i64)
      ensure
        Hotdish::DiskOwner.uid = LibC.getuid.to_s
      end
      handed = harness.runner.calls.index { |call| call.command == "sudo" && call.args == ["-n", Hotdish::Paths.helper, "own-vm-disk", path] }.not_nil!
      info = harness.runner.calls.index { |call| call.command == "qemu-img" && call.args[0] == "info" }.not_nil!
      (handed < info).should be_true
      harness.runner.ran?("qemu-img", "resize").should be_true
    end

    it "leaves a running vm's disk files with libvirt" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      path = Hotdish::Paths.disk("hdl-t3")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(path, "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.runner.on("virsh", host_args("domblklist", "hdl-t3"), stdout: fx("domblklist_details.txt").gsub("/var/lib/hdlab/disks/hdl-t3.qcow2", path))
      Hotdish::DiskOwner.uid = "someone-else"
      begin
        harness.host.grow_disk("hdl-t3", 16_i64)
      ensure
        Hotdish::DiskOwner.uid = LibC.getuid.to_s
      end
      harness.runner.ran?("sudo").should be_false
    end

    it "rejects shrinking" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("hdl-t3"), "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      expect_raises(Hotdish::Host::Error, /only grow/) { harness.host.grow_disk("hdl-t3", 4_i64) }
      harness.runner.ran?("virsh", host_args("blockresize")).should be_false
      harness.runner.ran?("qemu-img", "resize").should be_false
    end

    it "does nothing at the same size" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("hdl-t3"), "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.host.grow_disk("hdl-t3", 8_i64)
      harness.runner.ran?("virsh", host_args("blockresize")).should be_false
      harness.runner.ran?("qemu-img", "resize").should be_false
    end

    it "treats a paused domain as running" do
      harness = SpecSupport::Harness.new(domain_state: "paused")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("hdl-t3"), "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.host.grow_disk("hdl-t3", 16_i64)
      harness.runner.ran?("virsh", host_args("blockresize")).should be_true
    end

    it "fails when the disk is missing" do
      harness = SpecSupport::Harness.new
      expect_raises(Hotdish::Host::Error, /no disk/) { harness.host.grow_disk("ghost", 10_i64) }
    end

    it "keeps the pending growth when the guest can't run the commands" do
      harness = SpecSupport::Harness.new(domain_state: "shut off")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("hdl-t3"), "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.host.grow_disk("hdl-t3", 16_i64)
      harness.host.growth_pending?("hdl-t3").should be_true
      harness.runner.handle do |command, args, input|
        next unless command == "virsh" && args[0]? == "-q" && input.try { |text| text.includes?("guest-exec") && !text.includes?("guest-exec-status") }
        SpecSupport::ScriptedRunner.result("", "error: Guest agent is not responding", 1)
      end
      harness.host.run_pending_growth("hdl-t3", 1.second)
      harness.host.growth_pending?("hdl-t3").should be_true
    end

    it "clears the pending growth once the guest commands ran" do
      harness = SpecSupport::Harness.new(domain_state: "shut off")
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("hdl-t3"), "x")
      harness.runner.on("qemu-img", "info", stdout: fx("qemu_img_info.json"))
      harness.host.grow_disk("hdl-t3", 16_i64)
      harness.host.run_pending_growth("hdl-t3", 1.second)
      harness.host.growth_pending?("hdl-t3").should be_false
    end
  end

  describe "#remove_domain" do
    it "destroys, undefines with nvram and removes files" do
      harness = SpecSupport::Harness.new
      Dir.mkdir_p(Hotdish::Paths.disks)
      Dir.mkdir_p(Hotdish::Paths.console_logs)
      Dir.mkdir_p(File.join(Hotdish::Paths.seeds, "web01"))
      File.write(Hotdish::Paths.disk("web01"), "x")
      File.write(Hotdish::Paths.console_log("web01"), "x")
      File.write(File.join(Hotdish::Paths.seeds, "web01", "seed.iso"), "x")
      harness.host.remove_domain("web01")
      harness.runner.ran?("virsh", host_args("destroy", "web01")).should be_true
      harness.runner.ran?("virsh", host_args("undefine", "web01", "--nvram")).should be_true
      File.exists?(Hotdish::Paths.disk("web01")).should be_false
      File.exists?(Hotdish::Paths.console_log("web01")).should be_false
      Dir.exists?(File.join(Hotdish::Paths.seeds, "web01")).should be_false
    end

    it "ignores a domain that is not running" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("destroy"), stderr: "error: Requested operation is not valid: domain is not running", exit_code: 1)
      harness.host.remove_domain("web01")
      harness.runner.ran?("virsh", host_args("undefine")).should be_true
    end

    it "falls back to undefine without nvram when it is unsupported" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("undefine", "web01", "--nvram"), stderr: "error: unsupported flags (0x4) in function qemuDomainUndefineFlags", exit_code: 1)
      harness.host.remove_domain("web01")
      harness.runner.ran?("virsh", host_args("undefine", "web01", "--managed-save")).should be_true
    end

    it "still removes files when the domain is already gone" do
      harness = SpecSupport::Harness.new
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("web01"), "x")
      harness.runner.on("virsh", host_args("destroy"), stderr: "error: failed to get domain 'web01'", exit_code: 1)
      harness.runner.on("virsh", host_args("undefine"), stderr: "error: failed to get domain 'web01'", exit_code: 1)
      harness.host.remove_domain("web01")
      File.exists?(Hotdish::Paths.disk("web01")).should be_false
    end

    it "removes leftover extra disk files even when the domain is gone, and leaves other VMs' files alone" do
      harness = SpecSupport::Harness.new
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("web01"), "x")
      File.write(Hotdish::Paths.data_disk("web01", "data"), "x")
      File.write(Hotdish::Paths.data_disk("web01-b", "data"), "x")
      File.write(File.join(Hotdish::Paths.disks, "web01_data.qcow2.moving"), "x")
      harness.runner.on("virsh", host_args("destroy"), stderr: "error: failed to get domain 'web01'", exit_code: 1)
      harness.runner.on("virsh", host_args("undefine"), stderr: "error: failed to get domain 'web01'", exit_code: 1)
      harness.host.remove_domain("web01")
      File.exists?(Hotdish::Paths.data_disk("web01", "data")).should be_false
      File.exists?(Hotdish::Paths.data_disk("web01-b", "data")).should be_true
      File.exists?(File.join(Hotdish::Paths.disks, "web01_data.qcow2.moving")).should be_true
    end

    it "keeps the extra disk files when asked to, and still removes the main disk" do
      harness = SpecSupport::Harness.new
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("web01"), "x")
      File.write(Hotdish::Paths.data_disk("web01", "data"), "x")
      File.write(Hotdish::Paths.data_disk("web01", "logs"), "x")
      harness.host.remove_domain_keeping_data_disks("web01")
      harness.runner.ran?("virsh", host_args("undefine", "web01", "--nvram")).should be_true
      File.exists?(Hotdish::Paths.disk("web01")).should be_false
      File.exists?(Hotdish::Paths.data_disk("web01", "data")).should be_true
      File.exists?(Hotdish::Paths.data_disk("web01", "logs")).should be_true
    end

    it "raises on other undefine failures and keeps the disk" do
      harness = SpecSupport::Harness.new
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(Hotdish::Paths.disk("web01"), "x")
      harness.runner.on("virsh", host_args("undefine"), stderr: "error: internal error: something broke", exit_code: 1)
      expect_raises(Hotdish::Host::Error) { harness.host.remove_domain("web01") }
      File.exists?(Hotdish::Paths.disk("web01")).should be_true
    end
  end

  describe "#set_ip_filter" do
    it "updates the interface matched by mac, live and config when running" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      harness.host.set_ip_filter("web01", "52:54:00:AA:BB:10", "10.77.0.10")
      update = harness.runner.find("virsh", host_args("update-device")).not_nil!
      update.args.should eq(host_args("update-device", "web01", "/dev/stdin", "--config", "--live"))
      xml = XML.parse(update.input.not_nil!)
      xml.xpath_node("/interface/mac").not_nil!["address"].should eq("52:54:00:aa:bb:10")
      xml.xpath_node("/interface/filterref/parameter").not_nil!["name"].should eq("IP")
    end

    it "writes one IP parameter per address and keeps a single filterref" do
      harness = SpecSupport::Harness.new(domain_state: "running")
      harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "10.77.0.11", "fd00::10"])
      update = harness.runner.find("virsh", host_args("update-device")).not_nil!
      xml = XML.parse(update.input.not_nil!)
      xml.xpath_nodes("/interface/filterref").size.should eq(1)
      xml.xpath_nodes("/interface/filterref/parameter").map { |node| {node["name"], node["value"]} }.should eq([{"IP", "10.77.0.10"}, {"IP", "10.77.0.11"}, {"IPV6", "fd00::10"}])
    end

    it "rejects an empty or invalid address list before calling virsh" do
      harness = SpecSupport::Harness.new
      expect_raises(Hotdish::Host::Error) { harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", [] of String) }
      expect_raises(Hotdish::Host::Error, /isn't a valid filter address/) { harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.0.0.1", "nope"]) }
      harness.runner.ran?("virsh", host_args("update-device")).should be_false
    end

    it "only touches the config when stopped" do
      harness = SpecSupport::Harness.new(domain_state: "shut off")
      harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", "10.77.0.10")
      harness.runner.find("virsh", host_args("update-device")).not_nil!.args.should eq(host_args("update-device", "web01", "/dev/stdin", "--config"))
    end

    it "fails for an unknown mac" do
      harness = SpecSupport::Harness.new
      expect_raises(Hotdish::Host::Error, /no network interface/) { harness.host.set_ip_filter("web01", "52:54:00:ff:ff:ff", "10.0.0.1") }
    end

    it "can be skipped for hosts without nwfilter support" do
      harness = SpecSupport::Harness.new
      harness.host.skip_ip_filter = true
      harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", "10.77.0.10")
      harness.runner.ran?("virsh", host_args("update-device")).should be_false
    end
  end

  describe "#guest_interfaces" do
    it "parses domifaddr from the agent" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("domifaddr", "web01", "--source", "agent"), stdout: fx("domifaddr_agent.txt"))
      harness.host.guest_interfaces("web01").map(&.name).should contain("enp1s0")
    end

    it "raises AgentUnavailable when the agent is down" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("domifaddr"), stderr: "error: Guest agent is not responding: QEMU guest agent is not connected", exit_code: 1)
      expect_raises(Hotdish::Host::AgentUnavailable) { harness.host.guest_interfaces("web01") }
    end
  end

  describe "#cancel_domain_job" do
    it "aborts the job and ignores an idle domain" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("domjobabort"), stderr: "error: Requested operation is not valid: no job is active on the domain", exit_code: 1)
      harness.host.cancel_domain_job("web01")
      harness.runner.ran?("virsh", host_args("domjobabort", "web01")).should be_true
    end

    it "raises on other failures" do
      harness = SpecSupport::Harness.new
      harness.runner.on("virsh", host_args("domjobabort"), stderr: "error: boom", exit_code: 1)
      expect_raises(Hotdish::Host::Error) { harness.host.cancel_domain_job("web01") }
    end
  end

  describe "backup and restore" do
    it "delegates to the local pipeline" do
      harness = SpecSupport::Harness.new
      target = Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
      request = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/1", target, "age1abc", {} of String => String)
      result = harness.host.backup(request, harness.reporter)
      result.object_prefix.should eq("hotdish/web01/1")
      harness.backup_calls.should eq([request])
      restore = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", "hotdish/web01/1", target, "AGE-SECRET", nil, 2, 2048_i64, "ubuntu24.04", "qemu", "deadbeef", 1024_i64, 2147483648_i64, 1048576_i64)
      harness.host.restore(restore, harness.reporter)
      harness.restore_calls.size.should eq(1)
    end
  end

  describe "helper commands" do
    it "calls the helper through sudo and parses json" do
      harness = SpecSupport::Harness.new
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "pending-updates", stdout: fx("pending_updates.json"))
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "smart", stdout: fx("smart.json"))
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "harden-check", stdout: fx("hardening_check.json"))
      harness.host.pending_updates.count.should eq(14)
      harness.host.smart.size.should eq(2)
      harness.host.hardening.size.should eq(3)
      harness.host.reboot_host
      harness.runner.ran?("sudo", "-n", Hotdish::Paths.helper, "reboot").should be_true
    end

    it "raises when the helper fails" do
      harness = SpecSupport::Harness.new
      harness.runner.on("sudo", "-n", Hotdish::Paths.helper, "smart", stderr: "sudo: a password is required", exit_code: 1)
      expect_raises(Hotdish::Shell::Error, /password/) { harness.host.smart }
    end

    it "reads the journal" do
      harness = SpecSupport::Harness.new
      harness.runner.on("journalctl", ["-u", "hotdish"], stdout: "2026-12-01T10:00:00+0000 host hotdish[1]: started\n")
      harness.host.journal(50).should contain("started")
      harness.runner.find("journalctl").not_nil!.args.should eq(["-u", "hotdish", "-n", "50", "--no-pager", "-o", "short-iso"])
      harness.host.journal(0)
      harness.runner.calls.last.args[3].should eq("1")
    end
  end
end

private def stub_inactive_xml(harness : SpecSupport::Harness, vcpus : Int32 = 2, memory_kb : Int64 = 2097152_i64) : Nil
  xml = "<domain><memory unit='KiB'>#{memory_kb}</memory><currentMemory unit='KiB'>#{memory_kb // 2}</currentMemory><vcpu placement='static' current='1'>#{vcpus}</vcpu><devices/></domain>"
  harness.runner.handle do |command, args, _|
    next unless command == "virsh" && args[2]? == "dumpxml" && args[3]? == "--inactive"
    SpecSupport::ScriptedRunner.result(xml)
  end
end

describe "Hotdish::LocalHost private networks" do
  net_missing = "error: failed to get network 'hd-priv-7'\nerror: Network not found: no network with matching name 'hd-priv-7'"

  it "defines, autostarts and starts a missing isolated network" do
    harness = SpecSupport::Harness.new
    state = :missing
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "net-info"
      state == :missing ? SpecSupport::ScriptedRunner.result("", net_missing, 1) : SpecSupport::ScriptedRunner.result("Name: hd-priv-7\nActive: no\nPersistent: yes\nAutostart: no\n")
    end
    harness.runner.handle do |command, args, _|
      state = :defined if command == "virsh" && args[2]? == "net-define"
      nil
    end
    harness.host.ensure_private_network("hd-priv-7")
    define = harness.runner.find("virsh", host_args("net-define")).not_nil!
    define.args.should eq(host_args("net-define", "/dev/stdin"))
    xml = XML.parse(define.input.not_nil!)
    xml.xpath_node("/network/name").not_nil!.content.should eq("hd-priv-7")
    bridge = xml.xpath_node("/network/bridge").not_nil!
    bridge["name"].should eq("hdp7")
    bridge["stp"].should eq("on")
    bridge["delay"].should eq("0")
    xml.xpath_node("/network/forward").should be_nil
    xml.xpath_node("/network/ip").should be_nil
    harness.runner.ran?("virsh", host_args("net-autostart", "hd-priv-7")).should be_true
    harness.runner.ran?("virsh", host_args("net-start", "hd-priv-7")).should be_true
    harness.runner.calls.select { |call| call.args.includes?("net-define") || call.args.includes?("net-info") }.each { |call| call.timeout.should eq(10.seconds) }
  end

  it "does nothing when the network is already defined, active and autostarted" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", host_args("net-info"), stdout: "Name: hd-priv-7\nActive: yes\nPersistent: yes\nAutostart: yes\n")
    harness.host.ensure_private_network("hd-priv-7")
    harness.runner.ran?("virsh", host_args("net-define")).should be_false
    harness.runner.ran?("virsh", host_args("net-start")).should be_false
    harness.runner.ran?("virsh", host_args("net-autostart")).should be_false
  end

  it "starts a defined but inactive network" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", host_args("net-info"), stdout: "Name: hd-priv-7\nActive: no\nPersistent: yes\nAutostart: yes\n")
    harness.host.ensure_private_network("hd-priv-7")
    harness.runner.ran?("virsh", host_args("net-start", "hd-priv-7")).should be_true
    harness.runner.ran?("virsh", host_args("net-define")).should be_false
  end

  it "rejects keys that do not look like private networks without calling virsh" do
    harness = SpecSupport::Harness.new
    ["default", "hd-priv-", "hd-priv-7x", "hd-priv-7\n", "../hd-priv-7"].each do |key|
      expect_raises(Hotdish::Host::Error, /isn't a valid private network key/) { harness.host.ensure_private_network(key) }
      expect_raises(Hotdish::Host::Error, /isn't a valid private network key/) { harness.host.remove_private_network(key) }
    end
    harness.runner.calls.should be_empty
  end

  it "destroys and undefines, and tolerates a network that is already gone" do
    harness = SpecSupport::Harness.new
    harness.host.remove_private_network("hd-priv-7")
    harness.runner.ran?("virsh", host_args("net-destroy", "hd-priv-7")).should be_true
    harness.runner.ran?("virsh", host_args("net-undefine", "hd-priv-7")).should be_true

    gone = SpecSupport::Harness.new
    gone.runner.on("virsh", host_args("net-destroy"), stderr: "error: network 'hd-priv-7' is not active", exit_code: 1)
    gone.runner.on("virsh", host_args("net-undefine"), stderr: net_missing, exit_code: 1)
    gone.host.remove_private_network("hd-priv-7")

    broken = SpecSupport::Harness.new
    broken.runner.on("virsh", host_args("net-undefine"), stderr: "error: internal error", exit_code: 1)
    expect_raises(Hotdish::Host::Error, /internal error/) { broken.host.remove_private_network("hd-priv-7") }
  end

  it "attaches a virtio nic persistently and live when the domain is running" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    harness.runner.on("virsh", host_args("domiflist"), stdout: fx("domiflist_running.txt"))
    harness.host.attach_private_nic("web01", "hd-priv-7", "52:54:00:AA:BB:77")
    call = harness.runner.find("virsh", host_args("attach-interface")).not_nil!
    call.args.should eq(host_args("attach-interface", "web01", "network", "hd-priv-7", "--model", "virtio", "--mac", "52:54:00:aa:bb:77", "--config", "--live"))
    call.timeout.should eq(10.seconds)
  end

  it "attaches with config only when the domain is off, and skips a mac that is already there" do
    off = SpecSupport::Harness.new(domain_state: "shut off")
    off.runner.on("virsh", host_args("domiflist"), stdout: fx("domiflist_shutoff.txt"))
    off.host.attach_private_nic("web01", "hd-priv-7", "52:54:00:aa:bb:77")
    off.runner.find("virsh", host_args("attach-interface")).not_nil!.args.last.should eq("--config")

    present = SpecSupport::Harness.new
    present.runner.on("virsh", host_args("domiflist"), stdout: "Interface Type Source Model MAC\n-----\nvnet1 network hd-priv-7 virtio 52:54:00:aa:bb:77\n")
    present.host.attach_private_nic("web01", "hd-priv-7", "52:54:00:AA:BB:77")
    present.runner.ran?("virsh", host_args("attach-interface")).should be_false
  end

  it "rejects a bad mac or key before touching virsh" do
    harness = SpecSupport::Harness.new
    expect_raises(Hotdish::Host::Error, /isn't a valid MAC address/) { harness.host.attach_private_nic("web01", "hd-priv-7", "nope") }
    expect_raises(Hotdish::Host::Error, /isn't a valid private network key/) { harness.host.attach_private_nic("web01", "default", "52:54:00:aa:bb:77") }
    harness.runner.calls.should be_empty
  end

  it "detaches by mac, config and live when running" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    harness.runner.on("virsh", host_args("domiflist"), stdout: "Interface Type Source Model MAC\n-----\nvnet1 network hd-priv-7 virtio 52:54:00:aa:bb:77\n")
    harness.host.detach_private_nic("web01", "52:54:00:AA:BB:77")
    harness.runner.find("virsh", host_args("detach-interface")).not_nil!.args.should eq(host_args("detach-interface", "web01", "network", "--mac", "52:54:00:aa:bb:77", "--config", "--live"))
  end

  it "detach does nothing when the mac is absent" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    harness.runner.on("virsh", host_args("domiflist"), stdout: fx("domiflist_running.txt"))
    harness.host.detach_private_nic("web01", "52:54:00:aa:bb:77")
    harness.runner.ran?("virsh", host_args("detach-interface")).should be_false
  end

  it "detach uses only config when the domain is off" do
    harness = SpecSupport::Harness.new(domain_state: "shut off")
    harness.runner.on("virsh", host_args("domiflist"), stdout: "Interface Type Source Model MAC\n-----\n- network hd-priv-7 virtio 52:54:00:aa:bb:77\n")
    harness.host.detach_private_nic("web01", "52:54:00:aa:bb:77")
    harness.runner.find("virsh", host_args("detach-interface")).not_nil!.args.last.should eq("--config")
  end
end
