require "../spec_helper"
require "../../src/hotdish/cli/args"
require "../../src/hotdish/cli/rows"

describe "hotdish vm move" do
  it "parses the destination and switches" do
    options = Hotdish::CLI::Args.vm_move(["web01", "--to", "rack", "--address", "10.0.1.5", "--force-off", "--yes", "--wait"])
    options.name.should eq("web01")
    options.to.should eq("rack")
    options.address.should eq("10.0.1.5")
    options.force_off.should be_true
    options.yes.should be_true
    options.wait.should be_true
    options.check.should be_false
    bare = Hotdish::CLI::Args.vm_move(["web01"])
    bare.to.should be_nil
    bare.force_off.should be_false
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_move([] of String) }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_move(["web01", "db01"]) }
  end

  it "lists servers with the reason one can't take the vm" do
    json = JSON.parse(%({"vm": "web01", "host": "local", "destinations": [{"name": "rack", "free_addresses": 12, "usable": true, "reason": null}, {"name": "old", "free_addresses": 3, "usable": false, "reason": "update old to 0.1.32 or newer first"}]}))
    text = Hotdish::CLI::Rows.move_destinations(json)
    text.should contain("web01 is on local")
    text.should contain("rack  12              yes")
    text.should contain("update old to 0.1.32 or newer first")
  end

  it "prints the plan or what blocks it" do
    plan = JSON.parse(%({"vm_name": "web01", "source_name": "local", "target_name": "rack", "address": "10.0.1.2", "old_address": "10.0.0.2", "tailscale_ip": "100.80.1.2", "via": "Tailscale", "rate": 125000000, "measured": true, "running": true, "downtime_seconds": 200, "private_networks": ["back"], "problems": []}))
    text = Hotdish::CLI::Rows.move_plan(plan)
    text.should contain("downtime: about 4 minutes")
    text.should contain("link: 1000.0 Mbit/s, measured over Tailscale")
    text.should contain("new public ip: 10.0.1.2 (was 10.0.0.2)")
    text.should contain("tailscale ip stays 100.80.1.2")
    text.should contain("will leave these private networks: back")
    Hotdish::CLI::Args.vm_move(["web01"]).network_by_hand.should be_false
    Hotdish::CLI::Args.vm_move(["web01", "--to", "rack", "--network-by-hand"]).network_by_hand.should be_true
    layered = JSON.parse(%({"vm_name": "web01", "source_name": "local", "target_name": "rack", "address": "10.0.1.2", "running": false, "problems": [], "disks": [{"name": "main", "target": "vda", "files": 2, "bytes": 3200000000}, {"name": "data", "target": "vdb", "files": 1, "bytes": 500000000}], "snapshots": ["hd-20261201T000000Z"], "manual_network": true, "new_prefix": 28, "new_gateway": "10.0.1.1", "new_dns": ["1.1.1.1"]}))
    text = Hotdish::CLI::Rows.move_plan(layered)
    text.should contain("disk main (vda): 3.2 GB to copy in 2 files")
    text.should contain("disk data (vdb): 0.5 GB to copy")
    text.should contain("snapshots that move with it: hd-20261201T000000Z")
    text.should contain("after the move, set it from the console: address 10.0.1.2/28, gateway 10.0.1.1, dns 1.1.1.1")
    blocked = JSON.parse(%({"vm_name": "web01", "source_name": "local", "target_name": "rack", "problems": ["Remove web01's extra addresses first"]}))
    Hotdish::CLI::Rows.move_plan(blocked).should eq("moving web01 from local to rack\nit can't move yet:\nRemove web01's extra addresses first")
  end
end
