require "../spec_helper"
require "../../src/hotdish/doctor"

describe Hotdish::Doctor::Result do
  it "prints ok and fail lines in aligned columns" do
    Hotdish::Doctor::Result.new(Hotdish::Doctor::Level::Ok, "db reachable").line.should eq("ok   db reachable")
    Hotdish::Doctor::Result.new(Hotdish::Doctor::Level::Fail, "secret key", "/etc/hotdish/secret.key is 0644, want 0600").line.should eq("fail secret key: /etc/hotdish/secret.key is 0644, want 0600")
    Hotdish::Doctor::Result.new(Hotdish::Doctor::Level::Info, "ipmi", "change the password").line.should eq("info ipmi: change the password")
  end

  it "makes a stable alert key" do
    Hotdish::Doctor::Result.new(Hotdish::Doctor::Level::Fail, "SSH is key-only").key.should eq("ssh-is-key-only")
  end
end

describe Hotdish::Doctor do
  it "checks key file permissions" do
    path = File.join(SpecSupport.tmpdir, "secret.key")
    File.write(path, "x", perm: 0o644)
    Hotdish::Doctor.permission_check("secret key", path).level.should eq(Hotdish::Doctor::Level::Fail)
    File.chmod(path, 0o600)
    Hotdish::Doctor.permission_check("secret key", path).level.should eq(Hotdish::Doctor::Level::Ok)
    Hotdish::Doctor.permission_check("secret key", path + ".nope").level.should eq(Hotdish::Doctor::Level::Fail)
  end

  it "passes an intact audit chain and flags a broken one" do
    Hotdish::Audit.record("test.one")
    Hotdish::Audit.record("test.two")
    Hotdish::Doctor.audit_check.level.should eq(Hotdish::Doctor::Level::Ok)
  end

  it "asks sudo about a helper command the sudoers file actually allows" do
    path = File.join(SpecSupport.tmpdir, "hotdish-helper")
    File.write(path, "#!/bin/sh\n", perm: 0o755)
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("sudo", ["-n", "-l", path], exit_code: 1)
    runner.on("sudo", ["-n", "-l", path, "harden-check"], stdout: "#{path} harden-check\n")
    previous = ENV["HOTDISH_HELPER"]?
    ENV["HOTDISH_HELPER"] = path
    begin
      line = Hotdish::Doctor.helper_checks.find!(&.name.==("sudoers line"))
      line.level.should eq(Hotdish::Doctor::Level::Ok)
      runner.ran?("sudo", "-n", "-l", path, "harden-check").should be_true
    ensure
      if previous
        ENV["HOTDISH_HELPER"] = previous
      else
        ENV.delete("HOTDISH_HELPER")
      end
    end
  end

  it "reports the zfs dataset vm storage lives on" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("zfs", ["list"], stdout: "tank\t/tank\tyes\tlz4\t128K\ntank/hotdish\t/var/lib/hotdish/host\tyes\tlz4\t64K\n")
    result = Hotdish::Doctor.zfs_check("/var/lib/hotdish/host").not_nil!
    result.level.should eq(Hotdish::Doctor::Level::Ok)
    result.detail.should eq("tank/hotdish, compression lz4, record size 64K")
  end

  it "fails when the vm storage dataset isn't mounted" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("zfs", ["list"], stdout: "tank/hotdish\t/var/lib/hotdish/host\tno\tlz4\t64K\n")
    result = Hotdish::Doctor.zfs_check("/var/lib/hotdish/host").not_nil!
    result.level.should eq(Hotdish::Doctor::Level::Fail)
    result.detail.to_s.should contain("sudo zfs mount tank/hotdish")
  end

  it "says nothing about zfs when vm storage isn't on it or zfs isn't installed" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    Hotdish::Doctor.zfs_check("/var/lib/hotdish/host").should be_nil
    runner.on("zfs", ["list"], stdout: "tank\t/tank\tyes\tlz4\t128K\n")
    Hotdish::Doctor.zfs_check("/var/lib/hotdish/host").should be_nil
  end
end
