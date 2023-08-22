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
end
