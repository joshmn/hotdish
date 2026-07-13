require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

private def fake(scale : Float64 = 0.0) : Hotdish::FakeHost
  Hotdish::FakeHost.new(1_i64, "fake", scale, 7)
end

private def s3 : Hotdish::HostTypes::S3Target
  Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "bucket", "hotdish", "ak", "sk", false)
end

describe Hotdish::FakeHost do
  it "starts with seeded domains" do
    host = fake
    host.online?.should be_true
    host.list_domains.map(&.name).should eq(["web01", "db01", "build01"])
    web = host.domain("web01").not_nil!
    web.state.should eq(Hotdish::HostTypes::DomainState::Running)
    web.macs.should eq(["52:54:00:11:00:01"])
    host.domain("build01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
    host.domain("nope").should be_nil
    expect_raises(Hotdish::Host::NotFound) { host.adopt_info("nope") }
    host.adopt_info("db01").vcpus.should eq(4)
  end

  it "gives each seeded domain a distinct uuid" do
    host = fake
    host.list_domains.map(&.uuid).uniq.size.should eq(3)
  end

  describe "power" do
    it "moves through states" do
      host = fake
      host.power("web01", Hotdish::HostTypes::PowerAction::Shutdown)
      host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      host.agent_ping("web01").should be_false
      host.power("web01", Hotdish::HostTypes::PowerAction::Start)
      host.agent_ping("web01").should be_true
      host.power("web01", Hotdish::HostTypes::PowerAction::Reboot)
      host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
      host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      expect_raises(Hotdish::Host::Error) { host.power("web01", Hotdish::HostTypes::PowerAction::Reboot) }
    end

    it "raises for unknown domains" do
      expect_raises(Hotdish::Host::NotFound) { fake.power("nope", Hotdish::HostTypes::PowerAction::Start) }
    end
  end

  describe "resources" do
    it "changes vcpus and memory" do
      host = fake
      host.set_resources("web01", 6, 4096_i64)
      info = host.domain("web01").not_nil!
      info.vcpus.should eq(6)
      info.max_memory_kb.should eq(4096 * 1024)
    end

    it "grows disks and rejects shrinking" do
      host = fake
      host.grow_disk("web01", 40_i64)
      host.capacity.disk_allocated_virtual_bytes.should eq(180_i64 * 1073741824_i64)
      expect_raises(Hotdish::Host::Error, /only grow/) { host.grow_disk("web01", 10_i64) }
    end

    it "removes domains idempotently" do
      host = fake
      host.remove_domain("web01")
      host.remove_domain("web01")
      host.domain("web01").should be_nil
    end

    it "tracks private networks and extra nics per domain" do
      host = fake
      host.ensure_private_network("hd-priv-3")
      host.ensure_private_network("hd-priv-3")
      host.private_networks.should eq(["hd-priv-3"])
      host.attach_private_nic("web01", "hd-priv-3", "52:54:00:AA:00:01")
      host.private_nics("web01").should eq({"52:54:00:aa:00:01" => "hd-priv-3"})
      expect_raises(Hotdish::Host::Error, /no private network/) { host.attach_private_nic("web01", "hd-priv-9", "52:54:00:aa:00:02") }
      expect_raises(Hotdish::Host::NotFound) { host.attach_private_nic("nope", "hd-priv-3", "52:54:00:aa:00:02") }
      host.detach_private_nic("web01", "52:54:00:aa:00:01")
      host.detach_private_nic("web01", "52:54:00:aa:00:01")
      host.private_nics("web01").should be_empty
      host.attach_private_nic("web01", "hd-priv-3", "52:54:00:aa:00:03")
      host.remove_private_network("hd-priv-3")
      host.remove_private_network("hd-priv-3")
      host.private_networks.should be_empty
      host.private_nics("web01").should be_empty
      expect_raises(Hotdish::Host::Error, /isn't a valid private network key/) { host.ensure_private_network("default") }
    end

    it "records several filter addresses" do
      host = fake
      host.set_ip_filter("web01", "52:54:00:11:00:01", ["10.77.0.99", "10.77.0.100"])
      host.filter_addresses("web01").should eq(["10.77.0.99", "10.77.0.100"])
      host.filter_address("web01").should eq("10.77.0.99")
      expect_raises(Hotdish::Host::Error) { host.set_ip_filter("web01", "52:54:00:11:00:01", [] of String) }
    end

    it "records the ip filter and checks the mac" do
      host = fake
      host.set_ip_filter("web01", "52:54:00:11:00:01", "10.77.0.99")
      host.filter_address("web01").should eq("10.77.0.99")
      expect_raises(Hotdish::Host::Error) { host.set_ip_filter("web01", "52:54:00:ff:ff:ff", "10.77.0.98") }
    end
  end

  describe "guest agent" do
    it "answers canned commands" do
      host = fake
      host.exec("web01", ["uname", "-a"]).stdout.should start_with("Linux web01 ")
      host.exec("web01", ["/bin/bash", "-lc", "hostname"]).stdout.should eq("web01\n")
      host.exec("web01", ["whoami"]).stdout.should eq("root\n")
      host.exec("web01", ["echo", "hi"]).stdout.should eq("hi\n")
      host.exec("web01", ["cat"], input: "piped").stdout.should eq("piped")
      host.exec("web01", ["false"]).success?.should be_false
      missing = host.exec("web01", ["frobnicate", "now"])
      missing.exit_code.should eq(127)
      missing.stderr.should contain("command not found")
    end

    it "stores written files in memory and serves them back" do
      host = fake
      host.write_file("web01", "/root/s.sh", "echo hi\n", 0o700)
      host.file("web01", "/root/s.sh").should eq({"echo hi\n", 0o700})
      host.exec("web01", ["cat", "/root/s.sh"]).stdout.should eq("echo hi\n")
      host.exec("web01", ["cat", "/root/missing"]).exit_code.should eq(1)
    end

    it "raises AgentUnavailable for a stopped vm" do
      host = fake
      expect_raises(Hotdish::Host::AgentUnavailable) { host.exec("build01", ["hostname"]) }
      expect_raises(Hotdish::Host::AgentUnavailable) { host.write_file("build01", "/x", "y") }
      expect_raises(Hotdish::Host::AgentUnavailable) { host.guest_interfaces("build01") }
    end

    it "lists interfaces with the tailscale address" do
      host = fake
      interfaces = host.guest_interfaces("web01")
      interfaces.map(&.name).should eq(["lo", "eth0", "tailscale0"])
      interfaces[1].addresses.first.should eq("10.77.0.11")
      interfaces[1].mac.should eq("52:54:00:11:00:01")
    end
  end

  describe "provisioning" do
    it "validates the spec the same way the real host does" do
      host = fake
      expect_raises(Hotdish::LocalHost::CloudInit::Error) { host.provision(SpecSupport::Builders.spec(name: "Bad Name"), Hotdish::Jobs::MemoryReporter.new) }
      host.domain("Bad Name").should be_nil
    end

    it "logs the phases and adds a running domain" do
      host = fake
      reporter = Hotdish::Jobs::MemoryReporter.new
      scripts = [Hotdish::HostTypes::StartupScript.new("baseline", "echo hi")]
      uuid = host.provision(SpecSupport::Builders.spec(name: "app01", scripts: scripts, tailscale_key: "tskey-x"), reporter)
      host.domain("app01").not_nil!.uuid.should eq(uuid)
      host.domain("app01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      host.filter_address("app01").should eq("10.77.0.10")
      phases = reporter.updates.map(&.phase)
      phases.should contain("preparing disk")
      phases.should contain("waiting for guest agent")
      phases.should contain("waiting for cloud-init")
      phases.should contain("joining your tailnet")
      host.guest_interfaces("app01").map(&.name).should contain("tailscale0")
      host.console_log("app01").should contain("app01")
    end

    it "skips tailscale without a key" do
      host = fake
      reporter = Hotdish::Jobs::MemoryReporter.new
      host.provision(SpecSupport::Builders.spec(name: "app02"), reporter)
      reporter.lines.any?(&.includes?("skipping tailscale")).should be_true
      host.guest_interfaces("app02").map(&.name).should_not contain("tailscale0")
    end

    it "refuses a duplicate name" do
      expect_raises(Hotdish::Host::Error, /already has a VM named/) { fake.provision(SpecSupport::Builders.spec(name: "web01"), Hotdish::Jobs::MemoryReporter.new) }
    end

    it "stops when cancelled" do
      host = fake
      reporter = Hotdish::Jobs::MemoryReporter.new
      reporter.cancelled = true
      expect_raises(Hotdish::Jobs::Cancelled) { host.provision(SpecSupport::Builders.spec(name: "app03"), reporter) }
    end

    it "sleeps for real when the scale is above zero" do
      host = fake(0.001)
      started = Time.instant
      host.provision(SpecSupport::Builders.spec(name: "app04"), Hotdish::Jobs::MemoryReporter.new)
      (Time.instant - started).should be > 5.milliseconds
    end
  end

  describe "stats" do
    it "gives plausible host stats that move" do
      host = fake
      first = host.host_stats
      second = host.host_stats
      first.cpu_count.should eq(32)
      (0.0..100.0).should contain(first.cpu_percent)
      first.memory_used_kb.should be < first.memory_total_kb
      first.disks.size.should eq(2)
      first.network.map(&.interface).should eq(["eno1", "br0"])
      first.libvirtd_up.should be_true
      first.raid.first.degraded.should be_false
      {first.cpu_percent, first.load1, first.disk_read_bps}.should_not eq({second.cpu_percent, second.load1, second.disk_read_bps})
    end

    it "gives domain stats, with zeros for stopped domains" do
      stats = fake.domain_stats
      stats.map(&.name).should eq(["web01", "db01", "build01"])
      stats[0].cpu_percent.should be > 0
      stats[0].memory_used_kb.not_nil!.should be < stats[0].memory_total_kb
      stats[2].state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      stats[2].cpu_percent.should eq(0.0)
      stats[2].memory_used_kb.should be_nil
    end

    it "is deterministic for a given seed" do
      a = Hotdish::FakeHost.new(1_i64, "a", 0.0, 99)
      b = Hotdish::FakeHost.new(2_i64, "b", 0.0, 99)
      a.list_domains.map(&.uuid).should eq(b.list_domains.map(&.uuid))
      a.domain_stats.map(&.cpu_percent).should eq(b.domain_stats.map(&.cpu_percent))
    end

    it "reports capacity from the domains" do
      capacity = fake.capacity
      capacity.vcpus_allocated.should eq(8)
      capacity.memory_allocated_mb.should eq(2048 + 8192 + 4096)
      capacity.disk_free_bytes.should be < capacity.disk_total_bytes
    end
  end

  describe "console" do
    it "grows as it is read" do
      host = fake
      text, offset = host.console_read("web01", 0_i64)
      text.should contain("Booting Linux")
      again, newer = host.console_read("web01", offset)
      again.should contain("heartbeat")
      newer.should be > offset
      host.console_read("web01", 99_999_999_i64)[0].should start_with("[    0.000000]")
    end

    it "does not grow for a stopped domain" do
      host = fake
      host.console_read("build01", 0_i64).should eq({"", 0_i64})
    end

    it "returns the log tail" do
      host = fake
      host.console_log("web01", 20).bytesize.should be <= 20
    end

    it "serves an interactive serial shell" do
      host = fake
      io = host.open_serial("web01")
      buffer = Bytes.new(512)
      received = IO::Memory.new
      read_until = ->(needle : String) do
        deadline = Time.instant + 2.seconds
        until received.to_s.includes?(needle) || Time.instant > deadline
          count = io.read(buffer)
          break if count == 0
          received.write(buffer[0, count])
        end
      end
      read_until.call("root@web01:~# ")
      received.to_s.should contain("Ubuntu 24.04.1 LTS web01")
      io.write("hostname\r".to_slice)
      read_until.call("web01\r\nroot@web01:~# ")
      received.to_s.should contain("hostname")
      received.to_s.should contain("\r\nweb01\r\n")
      io.close
    end

    it "fails for a stopped domain and for vnc" do
      host = fake
      expect_raises(Hotdish::Host::Error) { host.open_serial("build01") }
      expect_raises(Hotdish::Host::Error, /no VNC console/) { host.open_vnc("web01") }
    end
  end

  describe "backup and restore" do
    it "simulates progress and returns a result" do
      host = fake
      reporter = Hotdish::Jobs::MemoryReporter.new
      request = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/42", s3, "age1abc", {"image" => "ubuntu-24.04"})
      result = host.backup(request, reporter)
      result.object_prefix.should eq("hotdish/web01/42")
      result.size_bytes.should be > 0
      result.sha256.size.should eq(64)
      JSON.parse(result.manifest)["vm_name"].as_s.should eq("web01")
      JSON.parse(result.manifest)["image"].as_s.should eq("ubuntu-24.04")
      JSON.parse(result.manifest)["incremental"].as_bool.should be_false
      reporter.updates.map(&.phase).should contain("uploading")
      reporter.updates.any? { |update| update.percent == 100.0 }.should be_true
    end

    it "restores as a new vm" do
      host = fake
      network = Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:aa:aa:aa", "10.77.0.50", 24, "10.77.0.1", ["1.1.1.1"])
      request = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", "hotdish/web01/42", s3, "AGE-SECRET-KEY", network, 2, 2048_i64, "ubuntu24.04", "qemu", "deadbeef", 1024_i64, 2147483648_i64, 1048576_i64)
      host.restore(request, Hotdish::Jobs::MemoryReporter.new)
      host.domain("web02").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      host.domain("web02").not_nil!.macs.should eq(["52:54:00:aa:aa:aa"])
      expect_raises(Hotdish::Host::Error, /already has a VM named/) { host.restore(request, Hotdish::Jobs::MemoryReporter.new) }
    end

    it "restores in place and needs the domain to exist" do
      host = fake
      in_place = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::InPlace, "web01", "web01", "p", s3, "k", nil, 2, 2048_i64, "ubuntu24.04", "qemu", "deadbeef", 1024_i64, 2147483648_i64, 1048576_i64)
      host.restore(in_place, Hotdish::Jobs::MemoryReporter.new)
      host.domain("web01").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      missing = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::InPlace, "ghost", "ghost", "p", s3, "k", nil, 2, 2048_i64, "ubuntu24.04", "qemu", "deadbeef", 1024_i64, 2147483648_i64, 1048576_i64)
      expect_raises(Hotdish::Host::NotFound) { host.restore(missing, Hotdish::Jobs::MemoryReporter.new) }
    end

    it "fails to back up an unknown vm" do
      request = Hotdish::HostTypes::BackupRequest.new("ghost", "p", s3, "age1abc", {} of String => String)
      expect_raises(Hotdish::Host::NotFound) { fake.backup(request, Hotdish::Jobs::MemoryReporter.new) }
    end

    it "refreshes an image and returns a digest" do
      reporter = Hotdish::Jobs::MemoryReporter.new
      sha = fake.refresh_image(SpecSupport::Builders.image, "https://example.com/noble.img", "https://example.com/SHA256SUMS", reporter)
      sha.size.should eq(64)
      reporter.updates.map(&.phase).should contain("downloading")
    end
  end

  describe "host lifecycle" do
    it "has pending updates that apt upgrade clears" do
      host = fake
      host.pending_updates.count.should eq(7)
      host.pending_updates.security_count.should eq(2)
      reporter = Hotdish::Jobs::MemoryReporter.new
      host.apt_upgrade(reporter)
      reporter.lines.should contain("Reading package lists...")
      host.pending_updates.count.should eq(0)
      host.pending_updates.reboot_required.should be_true
      host.reboot_host
      host.pending_updates.reboot_required.should be_false
    end

    it "returns smart, hardening and journal samples" do
      host = fake
      host.smart.all?(&.healthy).should be_true
      checks = host.hardening
      checks.size.should eq(9)
      checks.count { |check| !check.ok }.should eq(5)
      host.harden("apply")
      host.harden("confirm")
      host.hardening.count { |check| !check.ok }.should eq(1)
      host.journal(5).lines.size.should eq(5)
      host.journal(5000).lines.size.should eq(200)
    end

    it "can be taken offline" do
      host = fake
      host.online = false
      host.online?.should be_false
    end

    it "does nothing to cancel a job on a real domain" do
      fake.cancel_domain_job("web01")
      expect_raises(Hotdish::Host::NotFound) { fake.cancel_domain_job("ghost") }
    end
  end
end
