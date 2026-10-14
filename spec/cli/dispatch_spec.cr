require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

module DispatchSupport
  def self.commands : Array(Array(String))
    list = [] of Array(String)
    Hotdish::CLI::USAGE.each_line do |line|
      next unless line.starts_with?("  ")
      words = line.strip.split(' ')
      name = words[0]
      next if name.empty?
      subs = [] of String
      if second = words[1]?
        subs = second.split('|') if second =~ /\A[a-z][a-z-]*(\|[a-z][a-z-]*)*\z/ && second != name
      end
      if subs.empty?
        list << [name]
      else
        subs.each { |sub| list << [name, sub] }
      end
    end
    list.uniq
  end
end

describe "Hotdish::CLI dispatch" do
  it "finds every command in the usage text" do
    names = DispatchSupport.commands.map(&.first).to_set
    %w[serve admin agent export import setting doctor upgrade version login vm provision backup ip host audit].each do |name|
      names.should contain(name)
    end
  end

  DispatchSupport.commands.each do |command|
    it "routes hotdish #{command.join(" ")} to its own parser" do
      code, output = CLISupport.capture { Hotdish::CLI.execute(command + ["-h"]) }
      code.should eq(0)
      output.strip.should_not be_empty
      output.should_not contain("unknown command")
    end
  end

  it "answers help and no command" do
    CLISupport.capture { Hotdish::CLI.execute(["help"]) }[0].should eq(0)
    CLISupport.capture { Hotdish::CLI.execute([] of String) }[0].should eq(2)
  end

  it "rejects an unknown command with a usage exit code" do
    Hotdish::CLI.execute(["frobnicate"]).should eq(2)
    Hotdish::CLI.execute(["vm", "frobnicate"]).should eq(2)
  end

  it "reaches the import and setting parsers with bad input" do
    Hotdish::CLI.execute(["import"]).should eq(2)
    Hotdish::CLI.execute(["setting", "get", "x"]).should eq(2)
  end
end
