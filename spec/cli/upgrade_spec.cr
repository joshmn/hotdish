require "../spec_helper"
require "../../src/hotdish/cli/upgrade"

describe Hotdish::CLI::Upgrade do
  release = JSON.parse(<<-JSON)
    {"tag_name":"v0.2.0","assets":[
      {"id":1,"name":"hotdish-linux-amd64"},
      {"id":2,"name":"hotdish-linux-amd64.minisig"},
      {"id":3,"name":"hotdish-linux-arm64"},
      {"id":4,"name":"hotdish-linux-arm64.minisig"},
      {"id":5,"name":"SHA256SUMS"}
    ]}
    JSON

  it "picks the assets for an architecture" do
    assets = Hotdish::CLI::Upgrade.pick_assets(release, "arm64")
    assets.tag.should eq("v0.2.0")
    assets.binary.id.should eq(3)
    assets.signature.id.should eq(4)
    assets.sums.id.should eq(5)
  end

  it "complains about a missing asset" do
    broken = JSON.parse(%({"tag_name":"v1","assets":[{"id":1,"name":"hotdish-linux-amd64"}]}))
    expect_raises(Hotdish::CLI::Failure, /minisig/) { Hotdish::CLI::Upgrade.pick_assets(broken, "amd64") }
  end

  it "finds checksums in sha256sum output" do
    sums = "aaa111  hotdish-linux-amd64\nbbb222 *hotdish-linux-arm64\n"
    Hotdish::CLI::Upgrade.checksum_for(sums, "hotdish-linux-amd64").should eq("aaa111")
    Hotdish::CLI::Upgrade.checksum_for(sums, "hotdish-linux-arm64").should eq("bbb222")
    Hotdish::CLI::Upgrade.checksum_for(sums, "other").should be_nil
  end

  it "compares versions with and without the v" do
    Hotdish::CLI::Upgrade.same_version?("v#{Hotdish::VERSION}").should be_true
    Hotdish::CLI::Upgrade.same_version?("v99.0.0").should be_false
  end

  it "verifies a file against its checksum" do
    path = File.join(SpecSupport.tmpdir, "bin")
    File.write(path, "hello")
    good = Digest::SHA256.hexdigest("hello")
    Hotdish::CLI::Upgrade.verify_checksum(path, "#{good}  hotdish-linux-amd64\n", "hotdish-linux-amd64")
    expect_raises(Hotdish::CLI::Failure, /mismatch/) do
      Hotdish::CLI::Upgrade.verify_checksum(path, "#{"0" * 64}  hotdish-linux-amd64\n", "hotdish-linux-amd64")
    end
  end

  it "reads the github token from the flag, then the env, then the file" do
    original = Hotdish::Paths.etc
    Hotdish::Paths.etc = SpecSupport.tmpdir
    begin
      ENV.delete("GITHUB_TOKEN")
      expect_raises(Hotdish::CLI::Failure, /no github token/) { Hotdish::CLI::Upgrade.github_token(nil) }
      File.write(File.join(Hotdish::Paths.etc, "github-token"), "fromfile\n")
      Hotdish::CLI::Upgrade.github_token(nil).should eq("fromfile")
      ENV["GITHUB_TOKEN"] = "fromenv"
      Hotdish::CLI::Upgrade.github_token(nil).should eq("fromenv")
      Hotdish::CLI::Upgrade.github_token("flag").should eq("flag")
    ensure
      ENV.delete("GITHUB_TOKEN")
      Hotdish::Paths.etc = original
    end
  end
end
