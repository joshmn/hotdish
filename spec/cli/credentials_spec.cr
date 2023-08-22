require "../spec_helper"
require "../../src/hotdish/cli/credentials"

describe Hotdish::CLI::Credentials do
  it "writes the file at 0600 and reads it back" do
    dir = SpecSupport.tmpdir
    path = File.join(dir, "nested", "hotdish", "credentials")
    Hotdish::CLI::Credentials.new("https://panel.example", "tok123").save(path)
    (File.info(path).permissions.value & 0o777).should eq(0o600)
    (File.info(File.dirname(path)).permissions.value & 0o777).should eq(0o700)
    loaded = Hotdish::CLI::Credentials.load(path)
    loaded.url.should eq("https://panel.example")
    loaded.token.should eq("tok123")
    Hotdish::CLI::Credentials.insecure?(path).should be_false
  end

  it "tightens an existing loose file" do
    dir = SpecSupport.tmpdir
    path = File.join(dir, "credentials")
    File.write(path, "old", perm: 0o644)
    Hotdish::CLI::Credentials.insecure?(path).should be_true
    Hotdish::CLI::Credentials.new("http://x:8040", "t").save(path)
    (File.info(path).permissions.value & 0o777).should eq(0o600)
  end

  it "says to log in when there is no file" do
    expect_raises(Hotdish::CLI::Failure, /hotdish login/) do
      Hotdish::CLI::Credentials.load(File.join(SpecSupport.tmpdir, "missing"))
    end
  end

  it "rejects a mangled file" do
    path = File.join(SpecSupport.tmpdir, "credentials")
    File.write(path, "just some words", perm: 0o600)
    expect_raises(Hotdish::CLI::Failure) { Hotdish::CLI::Credentials.load(path) }
  end

  it "prefers the environment when both values are set" do
    path = File.join(SpecSupport.tmpdir, "credentials")
    Hotdish::CLI::Credentials.new("http://file", "filetoken").save(path)
    ENV["HOTDISH_URL"] = "http://env"
    ENV["HOTDISH_TOKEN"] = "envtoken"
    begin
      Hotdish::CLI::Credentials.resolve(path).token.should eq("envtoken")
    ensure
      ENV.delete("HOTDISH_URL")
      ENV.delete("HOTDISH_TOKEN")
    end
    Hotdish::CLI::Credentials.resolve(path).token.should eq("filetoken")
  end
end
