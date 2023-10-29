require "../spec_helper"
require "../../src/hotdish/cli/upgrade"

describe Hotdish::CLI::Upgrade do
  release = JSON.parse(<<-JSON)
    {"tag_name":"v0.2.0","assets":[
      {"id":1,"name":"hotdish-linux-amd64"},
      {"id":2,"name":"hotdish-linux-amd64.minisig"},
      {"id":3,"name":"hotdish-linux-arm64"},
      {"id":4,"name":"hotdish-linux-arm64.minisig"},
      {"id":5,"name":"hotdish-deploy.tar.gz"},
      {"id":6,"name":"hotdish-deploy.tar.gz.minisig"},
      {"id":7,"name":"SHA256SUMS"}
    ]}
    JSON

  it "picks the assets for an architecture" do
    assets = Hotdish::CLI::Upgrade.pick_assets(release, "arm64")
    assets.tag.should eq("v0.2.0")
    assets.binary.id.should eq(3)
    assets.signature.id.should eq(4)
    assets.deploy.id.should eq(5)
    assets.deploy_signature.id.should eq(6)
  end

  it "complains about a missing asset" do
    broken = JSON.parse(%({"tag_name":"v1","assets":[{"id":1,"name":"hotdish-linux-amd64"}]}))
    expect_raises(Hotdish::CLI::Failure, /minisig/) { Hotdish::CLI::Upgrade.pick_assets(broken, "amd64") }
  end

  it "compares versions with and without the v" do
    Hotdish::CLI::Upgrade.same_version?("v#{Hotdish::VERSION}").should be_true
    Hotdish::CLI::Upgrade.same_version?("v99.0.0").should be_false
  end

  it "knows when a release is older" do
    Hotdish::CLI::Upgrade.older?("v0.1.0", "0.2.0").should be_true
    Hotdish::CLI::Upgrade.older?("v0.10.0", "0.9.0").should be_false
    Hotdish::CLI::Upgrade.older?("v1.0.0", "1.0.0").should be_false
    Hotdish::CLI::Upgrade.older?("v0.2.1", "0.2.0").should be_false
  end

  it "calls the helper directly as root and through sudo otherwise" do
    command, arguments = Hotdish::CLI::Upgrade.helper_command(["install-release", "a"])
    if LibC.getuid == 0
      command.should eq(Hotdish::Paths.helper)
    else
      command.should eq("sudo")
      arguments.first(3).should eq(["-n", Hotdish::Paths.helper, "install-release"])
    end
  end

  it "reads the github token from the env, then the file" do
    original = Hotdish::Paths.etc
    Hotdish::Paths.etc = SpecSupport.tmpdir
    begin
      ENV.delete("GITHUB_TOKEN")
      expect_raises(Hotdish::CLI::Failure, /no github token/) { Hotdish::CLI::Upgrade.github_token(false) }
      File.write(File.join(Hotdish::Paths.etc, "github-token"), "fromfile\n")
      Hotdish::CLI::Upgrade.github_token(false).should eq("fromfile")
      ENV["GITHUB_TOKEN"] = "fromenv"
      Hotdish::CLI::Upgrade.github_token(false).should eq("fromenv")
    ensure
      ENV.delete("GITHUB_TOKEN")
      Hotdish::Paths.etc = original
    end
  end
end
