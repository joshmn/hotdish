require "./rigs"

describe "controller and agent over an in-memory transport" do
  it "registers the host, replays, reconciles and syncs config on hello" do
    rig = LoopRig.new
    rig.start
    rig.settle
    Hotdish::Hosts.get?(rig.host_id).should be_a(Hotdish::Remote::RemoteHost)
    rig.reconciled.should eq([rig.host_id])
    SpecSupport.eventually { rig.agent.client.configs.load }
    Hotdish.db.reader.query_one("SELECT agent_version FROM hosts WHERE id = ?", rig.host_id, as: String).should eq(Hotdish::VERSION)
    rig.remote.arch.should eq(Hotdish::Host::COMPILED_ARCH)
    rig.liveness.state(rig.host_id).should eq(Hotdish::Remote::Liveness::State::Online)
  end

  it "implements every host method as a request and response" do
    rig = LoopRig.new
    rig.start
    rig.settle
    host = rig.remote
    host.list_domains.first.name.should eq("web01")
    host.domain("web01").not_nil!.uuid.should eq("uuid-1")
    host.domain("missing").should be_nil
    reporter = Hotdish::Jobs::MemoryReporter.new
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(%({"name":"db01","vcpus":1,"ram_mb":512,"disk_gb":5,"image":{"name":"i","path":"/p","osinfo":"o","family":"ubuntu","arch":"amd64","username":"u","guest_agent_package":"qemu-guest-agent"},"network":{"bridge":"br0","mac":"52:54:00:00:00:01","address":"10.0.0.2","prefix":24,"gateway":"10.0.0.1","dns":["1.1.1.1"]},"username":"u","ssh_keys":[],"hotdish_public_key":"k","tailscale_auth_key":null,"startup_scripts":[],"virt_type":"kvm"}))
    host.provision(spec, reporter).should eq("uuid-db01")
    SpecSupport.eventually { reporter.lines.includes?("done") }
    reporter.lines.should eq(["starting db01", "done"])
    host.power("web01", Hotdish::HostTypes::PowerAction::Reboot)
    expect_raises(Hotdish::Host::NotFound) { host.power("ghost", Hotdish::HostTypes::PowerAction::Start) }
    host.set_resources("web01", 2, nil)
    host.grow_disk("web01", 30_i64)
    host.remove_domain("web01")
    host.set_ip_filter("web01", "52:54:00:00:00:01", ["10.0.0.2"])
    host.ensure_private_network("hd-priv-1")
    host.attach_private_nic("web01", "hd-priv-1", "52:54:00:00:00:09")
    host.detach_private_nic("web01", "52:54:00:00:00:09")
    host.remove_private_network("hd-priv-1")
    rig.agent.host.calls.select(&.includes?("private")).should eq(["ensure_private_network hd-priv-1", "attach_private_nic web01 hd-priv-1 52:54:00:00:00:09", "detach_private_nic web01 52:54:00:00:00:09", "remove_private_network hd-priv-1"])
    host.list_snapshots("web01").map(&.name).should eq(["hd-20261201T120000Z"])
    expect_raises(Hotdish::Host::NotFound) { host.list_snapshots("ghost") }
    host.create_snapshot("web01", "hd-20261201T130000Z", "after").description.should eq("after")
    snapshot_reporter = Hotdish::Jobs::MemoryReporter.new
    host.revert_snapshot("web01", "hd-20261201T120000Z", snapshot_reporter)
    host.delete_snapshot("web01", "hd-20261201T130000Z", snapshot_reporter)
    host.delete_all_snapshots("web01", snapshot_reporter)
    SpecSupport.eventually { snapshot_reporter.lines.includes?("merging hd-20261201T130000Z") }
    snapshot_reporter.lines.should eq(["rolling back web01", "merging hd-20261201T130000Z"])
    rig.agent.host.calls.select(&.includes?("snapshot")).should eq([
      "list_snapshots web01", "list_snapshots ghost", "create_snapshot web01 hd-20261201T130000Z after",
      "revert_snapshot web01 hd-20261201T120000Z", "delete_snapshot web01 hd-20261201T130000Z", "delete_all_snapshots web01",
    ])
    host.adopt_info("web01").name.should eq("web01")
    host.agent_ping("web01").should be_true
    host.exec("web01", ["uname", "-a"], nil, 5.seconds).stdout.should eq("ran uname -a")
    host.write_file("web01", "/tmp/x", "hi", 0o600)
    host.guest_interfaces("web01").should be_empty
    host.host_stats.cpu_count.should eq(4)
    host.domain_stats.should be_empty
    host.capacity.cpu_count.should eq(4)
    request = Hotdish::HostTypes::BackupRequest.new("web01", "hotdish/web01/1", Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "a", "s", false), "age1x", {} of String => String)
    host.backup(request, Hotdish::Jobs::MemoryReporter.new).object_prefix.should eq("hotdish/web01/1")
    restore = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", "p", request.s3, "AGE-SECRET", nil, 1, 512_i64, "ubuntu24.04", "kvm", "abc123", 10_i64, 20_i64, 30_i64)
    host.restore(restore, Hotdish::Jobs::MemoryReporter.new)
    host.cancel_domain_job("web01")
    image = Hotdish::HostTypes::ImageSpec.new("ubuntu", "/p", "o", "ubuntu", "amd64", "u", "qemu-guest-agent")
    host.refresh_image(image, "https://x/img", "https://x/sums", Hotdish::Jobs::MemoryReporter.new).should eq("/images/ubuntu")
    host.console_log("web01", 10).should eq("console of web01")
    host.console_read("web01", 4_i64).should eq({"more", 8_i64})
    host.pending_updates.count.should eq(0)
    host.apt_upgrade(Hotdish::Jobs::MemoryReporter.new)
    host.reboot_host
    host.smart.should be_empty
    host.hardening.should be_empty
    host.journal(12).should eq("journal 12")
  end

  it "sets up a vlan bridge on the agent and explains an old agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.remote.ensure_vlan_bridge("br0", 120).should eq("hdbr120")
    rig.agent.host.calls.should contain("ensure_vlan_bridge br0 120")
    rig.agent.host.as(SpecSupport::TestHost).vlan_error = "eno1 isn't set up by name in netplan"
    expect_raises(Hotdish::Host::Error, "eno1 isn't set up by name in netplan") { rig.remote.ensure_vlan_bridge("br0", 121) }
    rig.agent.host.as(SpecSupport::TestHost).vlan_error = "unknown method ensure_vlan_bridge"
    expect_raises(Hotdish::Host::Error, /update rack first/) { rig.remote.ensure_vlan_bridge("br0", 122) }
  end

  it "removes a vlan bridge on the agent and explains an old agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    rig.remote.remove_vlan_bridge(120)
    rig.agent.host.calls.should contain("remove_vlan_bridge 120")
    rig.agent.host.as(SpecSupport::TestHost).vlan_error = "hdbr121 still has vnet0 plugged into it, so vlan 121 stays. move or delete those vms first"
    expect_raises(Hotdish::Host::Error, "hdbr121 still has vnet0 plugged into it, so vlan 121 stays. move or delete those vms first") { rig.remote.remove_vlan_bridge(121) }
    rig.agent.host.as(SpecSupport::TestHost).vlan_error = "unknown method remove_vlan_bridge"
    error = expect_raises(Hotdish::Host::Error) { rig.remote.remove_vlan_bridge(122) }
    error.message.to_s.should contain("its agent is too old to remove VLANs")
  end

  it "gives vlan removal the same time as vlan setup" do
    Hotdish::Remote::Protocol.timeout("remove_vlan_bridge").should eq(Hotdish::Remote::Protocol.timeout("ensure_vlan_bridge"))
  end

  it "cancels a running job when the reporter is cancelled" do
    rig = LoopRig.new
    rig.agent.host.wait_for_cancel = true
    rig.start
    rig.settle
    reporter = Hotdish::Jobs::MemoryReporter.new
    request = Hotdish::HostTypes::BackupRequest.new("web01", "p", Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "a", "s", false), "age1x", {} of String => String)
    spawn do
      sleep 200.milliseconds
      reporter.cancelled = true
    end
    expect_raises(Hotdish::Jobs::Cancelled) { rig.remote.backup(request, reporter) }
  end

  it "delivers a cancel that was asked for while the host was away" do
    rig = LoopRig.new
    rig.agent.host.wait_for_cancel = true
    rig.start
    rig.settle
    reporter = Hotdish::Jobs::MemoryReporter.new
    request = Hotdish::HostTypes::BackupRequest.new("web01", "p", Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "a", "s", false), "age1x", {} of String => String)
    result = Channel(Exception?).new(1)
    spawn do
      rig.remote.backup(request, reporter)
      result.send(nil)
    rescue error
      result.send(error)
    end
    sleep 200.milliseconds
    rig.session.not_nil!.transport.close
    SpecSupport.eventually { !rig.remote.online? }
    reporter.cancelled = true
    sleep 1500.milliseconds
    rig.start
    select
    when error = result.receive
      error.should be_a(Hotdish::Jobs::Cancelled)
    when timeout(8.seconds)
      fail "the cancel never arrived"
    end
  end

  it "applies alert, audit and job events live, then acks them" do
    rig = LoopRig.new
    SpecSupport.add_vm(rig.host_id, "web01")
    rig.start
    rig.settle
    client = rig.agent.client
    client.emit("alert", LProtocol::AlertEvent.new("fire", "libvirtd_down", "host:rack", "libvirtd is not running"))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "host_disk", "host:rack", "the panel raises this one per disk"))
    client.emit("audit", LProtocol::AuditEvent.new("backup.scheduled", "scheduler", "vm:web01", {"size" => "10"}))
    client.emit("job", LProtocol::JobEvent.new("status", nil, status: "succeeded", kind: "backup", vm_name: "web01", ref: "r1", log: "line one\n", started_at: 10_i64, finished_at: 20_i64))
    SpecSupport.eventually { rig.agent.client.events.pending_count == 0 }
    Hotdish::Monitoring::Alerts.firing_for("host_disk").should be_empty
    alert = Hotdish::Monitoring::Alerts.firing_for("libvirtd_down").first
    alert.subject.should eq("host:rack")
    alert.host_id.should eq(rig.host_id)
    Hotdish.db.reader.query_one("SELECT actor FROM audit_log WHERE action = 'agent.backup.scheduled'", as: String).should eq("agent:rack/scheduler")
    job = Hotdish.db.reader.query_one("SELECT kind, status, actor, vm_name FROM jobs WHERE host_id = ?", rig.host_id, as: {String, String, String, String?})
    job.should eq({"backup", "succeeded", "agent:rack", "web01"})
    Hotdish.db.reader.query_one("SELECT target FROM audit_log WHERE action = 'agent.backup.scheduled'", as: String).should eq("vm:web01")
  end

  it "does not record the same agent job twice" do
    rig = LoopRig.new
    rig.start
    rig.settle
    event = LProtocol::JobEvent.new("status", nil, status: "failed", error: "boom", kind: "backup", vm_name: "web01", ref: "same")
    rig.agent.client.emit("job", event)
    rig.agent.client.emit("job", event)
    SpecSupport.eventually { rig.agent.client.events.pending_count == 0 }
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ?", rig.host_id, as: Int64).should eq(1)
  end

  it "replays events saved while the panel was away and rolls up past hours" do
    rig = LoopRig.new
    client = rig.agent.client
    old_minute = (Time.utc.to_unix // 3600 - 3) * 3600
    series = {"host" => {"cpu" => LProtocol::MetricValue.new(40.0, 60.0)}}
    client.emit("metric", LProtocol::MetricMinute.new(old_minute, series))
    client.emit("alert", LProtocol::AlertEvent.new("fire", "libvirtd_down", "host:rack", "down"))
    client.emit("metric", LProtocol::MetricMinute.new(old_minute + 60, series))
    rig.start
    rig.settle
    SpecSupport.eventually { client.events.pending_count == 0 }
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM metrics_1m WHERE host_id = ?", rig.host_id, as: Int64).should eq(2)
    Hotdish::Monitoring::Alerts.firing_for("libvirtd_down").size.should eq(1)
    rig.rolled_up.should eq([old_minute // 3600 * 3600])
    Hotdish.db.reader.query_one("SELECT behind_events FROM hosts WHERE id = ?", rig.host_id, as: Int64).should eq(0)
  end

  it "reports catching up while a replay drains" do
    rig = LoopRig.new
    rig.start
    SpecSupport.eventually { rig.status.in?("catching_up", "online") }
    rig.settle
  end

  it "feeds live metric events into the host stats cache" do
    rig = LoopRig.new
    rig.start
    rig.settle
    stats = rig.agent.host.host_stats
    rig.agent.client.emit_live("metric", LProtocol::MetricLive.new(stats, [] of Hotdish::HostTypes::DomainStats, Time.utc.to_unix))
    SpecSupport.eventually { rig.remote.latest_at > 0 }
    rig.agent.host.calls.clear
    rig.remote.host_stats.cpu_count.should eq(4)
  end

  it "refuses agents below the minimum version but keeps them reachable for an upgrade" do
    host_id = SpecSupport.add_remote_host("old")
    registry = Hotdish::Remote::SessionRegistry.new
    liveness = Hotdish::Remote::Liveness.new
    controller, agent_side = Hotdish::Remote::MemoryTransport.pair
    remote = registry.remote_for(host_id, "old")
    session = Hotdish::Remote::Session.new(host_id, "old", controller, remote, liveness, registry)
    spawn { session.run }
    agent_side.send(LProtocol::Hello.new("0.0.1", host_id, "old", 0_i64))
    error = SpecSupport.read_frame(agent_side).as(LProtocol::ErrorFrame)
    error.code.should eq("version_too_old")
    SpecSupport.eventually { remote.online? }
    Hotdish::Hosts.get?(host_id).should be_nil
    Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", host_id, as: String).should eq("offline")
    Hotdish.db.reader.query_one("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String).should eq("0.0.1")
    spawn { remote.self_upgrade("0.1.0") }
    request = SpecSupport.read_frame(agent_side).as(LProtocol::Request)
    request.method.should eq("self_upgrade")
    request.params["version"].as_s.should eq("0.1.0")
  end

  it "rejects a hello for another host id" do
    host_id = SpecSupport.add_remote_host("rack")
    registry = Hotdish::Remote::SessionRegistry.new
    controller, agent_side = Hotdish::Remote::MemoryTransport.pair
    remote = registry.remote_for(host_id, "rack")
    session = Hotdish::Remote::Session.new(host_id, "rack", controller, remote, Hotdish::Remote::Liveness.new, registry)
    spawn { session.run }
    agent_side.send(LProtocol::Hello.new("0.1.0", host_id + 5, "rack", 0_i64))
    SpecSupport.read_frame(agent_side).as(LProtocol::ErrorFrame).code.should eq("bad_hello")
  end

  it "drops the oldest session when the same agent reconnects" do
    rig = LoopRig.new
    rig.start
    rig.settle
    first = rig.session.not_nil!
    controller, agent_side = Hotdish::Remote::MemoryTransport.pair
    second = Hotdish::Remote::Session.new(rig.host_id, "rack", controller, rig.remote, rig.liveness, rig.registry)
    spawn { second.run }
    spawn { rig.agent.client.serve(agent_side) }
    SpecSupport.eventually { first.transport.closed? }
    SpecSupport.eventually { rig.registry.get?(rig.host_id).same?(second) }
  end

  it "builds the agent config from the database and settings" do
    host_id = SpecSupport.add_remote_host("rack")
    Dir.mkdir_p(Hotdish::Paths.keys)
    File.write(Hotdish::Keys.age_identity_path, "# public key: age1abc\nAGE-SECRET-KEY-STUB\n")
    Hotdish::Settings.set("s3.bucket", "bkt")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    Hotdish.db.writer.exec("INSERT INTO alert_channels (name, kind, format, target) VALUES ('ops', 'webhook', 'slack', 'https://hooks.slack.test/x')")
    config = Hotdish::Remote::ConfigBuilder.build(host_id)
    config.age_recipient.should eq("")
    config.s3.should be_nil
    vm = SpecSupport.add_vm(host_id, "web01")
    Hotdish.db.writer.exec("INSERT INTO backup_schedules (vm_id) VALUES (?)", vm)
    Hotdish::Remote::ConfigBuilder.build(host_id).age_recipient.should eq("age1abc")
    Hotdish::Remote::ConfigBuilder.build(host_id).s3.not_nil!.secret_key.should eq("SK")
    Hotdish::Remote::ConfigBuilder.host_s3_custom?(host_id).should be_false
    Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", Hotdish.secret_box.encrypt("HOSTAK"), Hotdish.secret_box.encrypt("HOSTSK"), "rack", host_id)
    own = Hotdish::Remote::ConfigBuilder.build(host_id).s3.not_nil!
    own.secret_key.should eq("HOSTSK")
    own.access_key.should eq("HOSTAK")
    own.prefix.should eq("rack")
    own.bucket.should eq("bkt")
    config.channels.map(&.format).should eq(["slack"])
    config.hosts.map(&.id).should eq([host_id])
    config.rule("host_disk").not_nil!.threshold.should eq(85.0)
  end

  it "pushes an empty dead man url so agents from before the panel took over stop pinging" do
    host_id = SpecSupport.add_remote_host("rack")
    Hotdish::Settings.set("deadman.url", "https://hc-ping.com/abc")
    Hotdish::Settings.set("deadman.interval_seconds", "90")
    config = Hotdish::Remote::ConfigBuilder.build(host_id)
    deadman = config.deadman.not_nil!
    deadman.url.should eq("")
    deadman.interval_seconds.should eq(90)
    json = config.to_json
    json.should contain(%("deadman":{"url":"","interval_seconds":90}))
    json.should_not contain("hc-ping.com")
    Hotdish::Settings.set("deadman.url", "")
    Hotdish::Remote::ConfigBuilder.build(host_id).deadman.not_nil!.url.should eq("")
  end

  it "syncs the empty dead man url to a connected agent" do
    Hotdish::Settings.set("deadman.url", "https://hc-ping.com/abc")
    rig = LoopRig.new
    rig.start
    rig.settle
    SpecSupport.eventually { !rig.agent.client.configs.load.nil? }
    rig.agent.client.configs.load.not_nil!.deadman.not_nil!.url.should eq("")
  end

  it "refuses to run an agent that was never enrolled" do
    SpecSupport.remote_paths
    expect_raises(Hotdish::Remote::Error, /enrolled/) { Hotdish::Remote::Agent.run(Hotdish::Config.new) }
  end
end
