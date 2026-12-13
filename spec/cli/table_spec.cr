require "../spec_helper"
require "../../src/hotdish/cli/table"

describe Hotdish::CLI::Table do
  it "aligns columns and trims trailing space" do
    text = Hotdish::CLI::Table.render(["name", "state"], [["web01", "running"], ["db", "off"]])
    text.should eq("name   state\nweb01  running\ndb     off")
  end

  it "widens a column for long headers" do
    text = Hotdish::CLI::Table.render(["tailscale", "x"], [["1", "2"]])
    text.lines.first.should eq("tailscale  x")
    text.lines.last.should eq("1          2")
  end

  it "flattens newlines inside cells" do
    text = Hotdish::CLI::Table.render(["a"], [["one\ntwo"]])
    text.lines.size.should eq(2)
    text.lines.last.should eq("one two")
  end

  it "says there's nothing to show when there are no rows" do
    Hotdish::CLI::Table.render(["a", "b"], [] of Array(String)).should eq("a  b\nnothing to show")
  end

  it "tolerates short rows" do
    Hotdish::CLI::Table.render(["a", "b"], [["x"]]).lines.last.should eq("x")
  end
end
