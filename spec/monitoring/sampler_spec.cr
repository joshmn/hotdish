require "./support/helpers"

describe Hotdish::Monitoring::Sampler do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
    Hotdish::Monitoring::Sampler.stats_timeout = 5.seconds
    Hotdish::Monitoring::Sampler.agent_timeout = 5.seconds
  end

  it "records host and vm stats and exposes the latest values" do
    host = MonitoringSpec::StubHost.new
    host.stats = MonitoringSpec.host_stats(cpu: 42.0)
    host.domains = [MonitoringSpec.domain_stats("web01", cpu: 7.5)]
    Hotdish::Monitoring::Sampler.sample(host, clock.now).should be_true
    Hotdish::Monitoring.latest_host(1_i64).not_nil!.cpu_percent.should eq 42.0
    Hotdish::Monitoring.latest_vm("web01").not_nil!.cpu_percent.should eq 7.5
    Hotdish::Monitoring.latest_vm("nope").should be_nil
    store = Hotdish::Monitoring.store
    store.ring(1_i64, "host", "cpu").not_nil!.last.should eq({clock.now, 42.0})
    store.ring(1_i64, "host", "mem").not_nil!.last.should eq({clock.now, 40.0})
    store.ring(1_i64, "host", "net_rx").not_nil!.last.should eq({clock.now, 5000.0})
    store.ring(1_i64, "vm:web01", "mem").not_nil!.last.should eq({clock.now, 25.0})
    store.ring(1_i64, "vm:web01", "net_tx").not_nil!.last.should eq({clock.now, 40.0})
  end

  it "publishes stats on the host and vm topics" do
    subscription = Hotdish::Events.hub.subscribe
    Hotdish::Events.hub.listen(subscription, "host:1")
    Hotdish::Events.hub.listen(subscription, "vm:web01")
    host = MonitoringSpec::StubHost.new
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    first = JSON.parse(subscription.channel.receive)
    second = JSON.parse(subscription.channel.receive)
    [first["topic"].as_s, second["topic"].as_s].sort.should eq ["host:1", "vm:web01"]
    first["type"].as_s.should eq "stats"
    Hotdish::Events.hub.unsubscribe(subscription)
  end

  it "skips offline hosts" do
    host = MonitoringSpec::StubHost.new
    host.up = false
    Hotdish::Monitoring::Sampler.sample(host, clock.now).should be_false
    Hotdish::Monitoring.latest_host(1_i64).should be_nil
  end

  it "does not let a hanging host stall the sample" do
    Hotdish::Monitoring::Sampler.stats_timeout = 100.milliseconds
    host = MonitoringSpec::StubHost.new
    host.hang_stats = true
    started = Time.monotonic
    Hotdish::Monitoring::Sampler.sample(host, clock.now).should be_false
    (Time.monotonic - started).should be < 2.seconds
    Hotdish::Monitoring.latest_host(1_i64).should be_nil
  end

  it "keeps going when one call raises" do
    host = MonitoringSpec::StubHost.new
    host.fail_stats = true
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now).should be_true
    Hotdish::Monitoring.latest_host(1_i64).should be_nil
    Hotdish::Monitoring.latest_vm("web01").should_not be_nil
  end

  it "tracks when a vm went down, including vms missing from the domain list" do
    MonitoringSpec.insert_vm("web01")
    MonitoringSpec.insert_vm("gone01")
    host = MonitoringSpec::StubHost.new
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    store = Hotdish::Monitoring.store
    store.vm_up?(1_i64, "web01").should be_true
    store.vm_down_since(1_i64, "gone01").should eq clock.now
    clock.advance(10)
    host.domains = [MonitoringSpec.domain_stats("web01", Hotdish::HostTypes::DomainState::ShutOff)]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    store.vm_down_since(1_i64, "web01").should eq clock.now
    store.vm_down_since(1_i64, "gone01").should eq clock.now - 10
    clock.advance(10)
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    store.vm_down_since(1_i64, "web01").should eq clock.now - 10
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    store.vm_down_since(1_i64, "web01").should be_nil
  end

  it "pings the agent of running ready vms and remembers when it stopped answering" do
    MonitoringSpec.insert_vm("web01")
    MonitoringSpec.insert_vm("db01")
    MonitoringSpec.insert_vm("new01", status: "provisioning")
    MonitoringSpec.insert_vm("off01")
    host = MonitoringSpec::StubHost.new
    host.pings["db01"] = false
    host.domains = [
      MonitoringSpec.domain_stats("web01"),
      MonitoringSpec.domain_stats("db01"),
      MonitoringSpec.domain_stats("new01"),
      MonitoringSpec.domain_stats("off01", Hotdish::HostTypes::DomainState::ShutOff),
    ]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
    host.ping_calls.sort.should eq ["db01", "web01"]
    store = Hotdish::Monitoring.store
    store.agent_state(1_i64, "web01").not_nil!.responsive.should be_true
    store.agent_bad_since(1_i64, "db01").should eq clock.now
    clock.advance(60)
    Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
    store.agent_bad_since(1_i64, "db01").should eq clock.now - 60
    host.pings["db01"] = true
    Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
    store.agent_bad_since(1_i64, "db01").should be_nil
  end

  it "treats a ping that hangs as unresponsive without blocking the others" do
    Hotdish::Monitoring::Sampler.agent_timeout = 100.milliseconds
    MonitoringSpec.insert_vm("web01")
    host = MonitoringSpec::StubHost.new
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    host.hang_ping = true
    Hotdish::Monitoring::Sampler.check_agents(host, clock.now)
    Hotdish::Monitoring.store.agent_bad_since(1_i64, "web01").should eq clock.now
  end

  it "records tailscale presence by device id or hostname" do
    MonitoringSpec.insert_vm("web01")
    MonitoringSpec.insert_vm("db01")
    Hotdish.db.writer.exec("UPDATE vms SET tailscale_device_id = 'dev-9' WHERE name = 'db01'")
    devices = [
      Hotdish::Tailscale::Device.new("dev-1", "web01", ["100.64.0.1"], true, nil),
      Hotdish::Tailscale::Device.new("dev-9", "renamed", ["100.64.0.2"], false, nil),
    ]
    Hotdish::Monitoring::Sampler.apply_tailscale(devices)
    Hotdish::Monitoring.store.tailscale("web01").should eq true
    Hotdish::Monitoring.store.tailscale("db01").should eq false
    Hotdish::Monitoring.store.tailscale("other").should be_nil
  end

  it "polls tailscale only when a client is configured" do
    MonitoringSpec.insert_vm("web01")
    Hotdish::Monitoring::Sampler.poll_tailscale
    Hotdish::Monitoring.store.tailscale("web01").should be_nil
    client = Hotdish::Tailscale::Client.new
    client.devices = [Hotdish::Tailscale::Device.new("d", "web01", [] of String, true, nil)]
    Hotdish::Tailscale.client = client
    Hotdish::Monitoring::Sampler.poll_tailscale
    Hotdish::Monitoring.store.tailscale("web01").should eq true
  end

  it "drops rings that stopped receiving samples" do
    host = MonitoringSpec::StubHost.new
    host.domains = [MonitoringSpec.domain_stats("web01")]
    Hotdish::Monitoring::Sampler.sample(host, clock.now)
    store = Hotdish::Monitoring.store
    store.prune_stale(clock.now + 100).should eq 0
    store.prune_stale(clock.now + 4000).should be > 0
    store.keys.should be_empty
    Hotdish::Monitoring.latest_vm("web01").should be_nil
  end
end
