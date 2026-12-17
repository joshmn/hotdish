require "./spec_helper"
require "../src/hotdish/application"

describe Hotdish::Application do
  it "shares locks and move gates between callers in one application" do
    app = Hotdish.application
    Hotdish::VMs::Service.create_lock.should be(app.capacity_lock)
    Hotdish::VMs::Move::Gate.for(7_i64).should be(app.move_gates.for(7_i64))
    Hotdish::Jobs.vm_lock(7_i64, "web").should be(app.jobs.vm_lock(7_i64, "web"))
    app.vlan_locks.for(7_i64).should be(app.vlan_locks.for(7_i64))
    app.vlan_locks.for(7_i64).should_not be(app.vlan_locks.for(8_i64))
    app.firewall_locks.for(7_i64).should_not be(app.vlan_locks.for(7_i64))
    lock = app.firewall_locks.for(7_i64)
    lock.synchronize { lock.synchronize { true } }.should be_true
  end

  it "keeps hosts, reservations and tickets local to each application" do
    left = Hotdish::Application.new
    right = Hotdish::Application.new
    host = Hotdish::FakeHost.new(7_i64, "first")
    left.hosts.register(host)
    left.hosts.get(7_i64).should be(host)
    right.hosts.get?(7_i64).should be_nil
    left.vm_locks.claim(7_i64, "web")
    right.vm_locks.busy?(7_i64, "web").should be_false
    left.move_gates.for(7_i64).should_not be(right.move_gates.for(7_i64))
    ticket = left.tickets.issue(1_i64, 7_i64)
    right.tickets.claim(ticket, 1_i64, 7_i64).should be_false
    left.tickets.claim(ticket, 1_i64, 7_i64).should be_true
  end

  it "keeps agent upgrades and console readers local to each application" do
    left = Hotdish::Application.new
    right = Hotdish::Application.new
    left.agent.upgrading.set(true)
    right.agent.upgrading.get.should be_false
    left.realtime.consoles.should be(left.realtime.consoles)
    left.realtime.consoles.should_not be(right.realtime.consoles)
    left.realtime.started.swap(true).should be_false
    right.realtime.started.get.should be_false
  end

  it "isolates the monitoring store, clock and alert history" do
    left = Hotdish::Application.new.monitoring
    right = Hotdish::Application.new.monitoring
    left.store.should_not be(right.store)
    left.clock = -> { Time.unix(1) }
    right.clock = -> { Time.unix(2) }
    left.clock.call.should eq(Time.unix(1))
    left.reconciler.clear_after = 7
    right.reconciler.clear_after.should eq(3)
    left.pending_notifications << 12_i64
    right.pending_notifications.should be_empty
  end

  it "shares Tailscale clients within an application and refreshes them on credential changes" do
    app = Hotdish::Application.new
    other = Hotdish::Application.new
    first = app.tailscale.fetch("id", "secret", "-")
    app.tailscale.fetch("id", "secret", "-").should be(first)
    app.tailscale.fetch("id", "new", "-").should_not be(first)
    other.tailscale.fetch("id", "secret", "-").should_not be(first)
    app.panel_node.should_not be(other.panel_node)
  end

  it "only hands off streams and fake transfers inside the same application" do
    left = Hotdish::Application.new
    right = Hotdish::Application.new
    token, pending = left.remote.streams.expect(7_i64)
    right.remote.streams.claim(token, 7_i64).should be_nil
    left.remote.streams.claim(token, 7_i64).should be(pending)
    lane = left.fake_move_lanes.for(token)
    left.fake_move_lanes.for(token).should be(lane)
    right.fake_move_lanes.for(token).should_not be(lane)
    left.fake_move_lanes.drop(token)
    left.fake_move_lanes.for(token).should_not be(lane)
  end

  it "runs shutdown once per application" do
    app = Hotdish::Application.new
    calls = 0
    2.times { app.shutdown { calls += 1 } }
    calls.should eq 1
  end
end
