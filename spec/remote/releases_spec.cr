require "../spec_helper"
require "../../src/hotdish/remote/releases"

describe Hotdish::Remote::Releases do
  it "only serves known release files for real version tags" do
    Hotdish::Remote::Releases.valid?("v0.1.9", "hotdish-linux-amd64").should be_true
    Hotdish::Remote::Releases.valid?("v0.1.9", "hotdish-deploy.tar.gz.minisig").should be_true
    Hotdish::Remote::Releases.valid?("v0.1.9", "../hotdish.db").should be_false
    Hotdish::Remote::Releases.valid?("latest", "hotdish-linux-amd64").should be_false
  end

  it "hands back a cached file without asking github" do
    folder = File.join(Hotdish::Remote::Releases.dir, "v9.9.9")
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "hotdish-linux-amd64"), "binary")
    Hotdish::Remote::Releases.fetch("v9.9.9", "hotdish-linux-amd64").should eq(File.join(folder, "hotdish-linux-amd64"))
  end

  it "says plainly when the panel has no token" do
    expect_raises(Hotdish::Remote::Error, /no GitHub token/) do
      Hotdish::Remote::Releases.fetch("v9.9.8", "hotdish-linux-amd64")
    end
  end
end
