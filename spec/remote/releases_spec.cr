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

  it "downloads each file once and doesn't make other files wait for a slow one" do
    source = ReleaseSpecs::GatedSource.new("hotdish-linux-amd64")
    results = Channel(String).new(4)
    2.times { spawn { results.send(Hotdish::Remote::Releases.fetch("v8.8.8", "hotdish-linux-amd64", source)) } }
    source.started.receive
    other = Channel(String).new(1)
    spawn { other.send(Hotdish::Remote::Releases.fetch("v8.8.8", "hotdish-deploy.tar.gz", source)) }
    select
    when path = other.receive
      File.read(path).should eq("hotdish-deploy.tar.gz")
    when timeout(2.seconds)
      source.gate.send(nil)
      fail "a different file had to wait for the slow download"
    end
    source.gate.send(nil)
    2.times { File.read(results.receive).should eq("hotdish-linux-amd64") }
    source.downloads.count("hotdish-linux-amd64").should eq(1)
  end
end

module ReleaseSpecs
  class GatedSource < Hotdish::Remote::Agent::Upgrade::Source
    getter downloads = [] of String
    getter gate = Channel(Nil).new
    getter started = Channel(Nil).new(4)

    def initialize(@slow : String)
    end

    def find(tag : String, names : Array(String)) : Hash(String, Hotdish::Remote::Agent::Upgrade::Asset)
      names.to_h { |name| {name, Hotdish::Remote::Agent::Upgrade::Asset.new(1_i64, name)} }
    end

    def download(asset : Hotdish::Remote::Agent::Upgrade::Asset, io : IO, limit : Int64, deadline : Time::Instant) : Nil
      @downloads << asset.name
      if asset.name == @slow
        @started.send(nil)
        @gate.receive
      end
      io << asset.name
    end
  end
end
