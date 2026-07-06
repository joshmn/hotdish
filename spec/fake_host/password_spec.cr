require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

private HASH = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"

describe "FakeHost passwords" do
  it "keeps the hash from provisioning and the ssh choice" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    host.sets_vm_passwords?.should be_true
    spec = SpecSupport::Builders.spec(name: "app01").copy_with(password_hash: HASH, ssh_password: true)
    host.provision(spec, Hotdish::Jobs::MemoryReporter.new)
    host.password_of("app01", "ubuntu").should eq(HASH)
    host.ssh_password?("app01").should be_true
  end

  it "sets and locks a password on a running domain and refuses a stopped one" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    host.set_user_password("web01", "ubuntu", HASH)
    host.password_of("web01", "ubuntu").should eq(HASH)
    host.set_user_password("web01", "ubuntu", nil)
    host.password_of("web01", "ubuntu").should eq("!")
    expect_raises(Hotdish::Host::AgentUnavailable) { host.set_user_password("build01", "ubuntu", HASH) }
    expect_raises(Hotdish::Host::NotFound) { host.set_user_password("nope", "ubuntu", HASH) }
  end
end
