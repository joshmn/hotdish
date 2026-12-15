require "../spec_helper"
require "../../src/hotdish"

private class EnvRunner < Hotdish::Shell::Runner
  getter envs = [] of Hash(String, String)?

  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    @envs << env
    Hotdish::Shell::Result.new(command, args, "running\n", "", 0, 0.seconds)
  end
end

describe Hotdish::Backups::Virsh do
  it "asks virsh for english output, since the answers are matched against english words" do
    runner = EnvRunner.new
    Hotdish::Shell.runner = runner
    Hotdish::Backups::Virsh.state("web01").should eq("running")
    env = runner.envs.last.not_nil!
    env["LC_ALL"].should eq("C")
    env["LANG"].should eq("C")
    env["LIBVIRT_DEFAULT_URI"].should_not be_empty
  end
end
