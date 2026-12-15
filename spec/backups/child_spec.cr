require "../spec_helper"
require "../../src/hotdish/backups/child"

describe Hotdish::Backups::Child do
  it "keeps output that hasn't been read yet after the command exits" do
    child = Hotdish::Backups::Child.new("printer", "/bin/sh", ["-c", "printf 'last bytes'"], Process::Redirect::Close, Process::Redirect::Pipe)
    child.wait.success?.should be_true
    child.output.gets_to_end.should eq("last bytes")
  ensure
    child.try(&.close)
  end
end
