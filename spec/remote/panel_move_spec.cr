require "./rigs"
require "../../src/hotdish/remote/panel_move"
require "../../src/hotdish/fake_host"

private class PanelRig
  getter registry = Hotdish::Remote::SessionRegistry.new
  getter host : Hotdish::FakeHost
  getter host_id : Int64
  getter client : Hotdish::Remote::Agent::Client

  def initialize(name : String = "rack")
    @host_id = SpecSupport.add_remote_host(name)
    Hotdish.db.writer.exec("UPDATE hosts SET address = '100.64.0.9' WHERE id = ?", @host_id)
    @host = Hotdish::FakeHost.new(@host_id, name, 0.0)
    link = Hotdish::Remote::Agent::Link.new("https://panel:8041", @host_id, name)
    @client = Hotdish::Remote::Agent.build(@host, link, SpecSupport.agent_database, Hotdish::SecretBox.new(Random::Secure.random_bytes(32)), SpecSupport::MemoryConnector.new, SpecSupport::RecordingNotifier.new)
  end

  def start : Nil
    liveness = Hotdish::Remote::Liveness.new(-> { Hotdish::Remote.now })
    controller, agent_side = Hotdish::Remote::MemoryTransport.pair
    remote = @registry.remote_for(@host_id, "rack")
    session = Hotdish::Remote::Session.new(@host_id, "rack", controller, remote, liveness, @registry)
    spawn { session.run }
    spawn { @client.serve(agent_side) }
    SpecSupport.eventually { Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", @host_id, as: String) == "online" }
  end

  def remote : Hotdish::Remote::RemoteHost
    @registry.remote?(@host_id).not_nil!
  end
end

private class OldAgentRemote < Hotdish::Remote::RemoteHost
  def online? : Bool
    true
  end

  def takes_panel? : Bool
    false
  end
end

private def josh : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("josh")
end

private def finished(id : Int64) : Hotdish::Jobs::Job
  SpecSupport.eventually(10.seconds) { Hotdish::Jobs.find(id).try(&.finished?) }
  Hotdish::Jobs.find(id).not_nil!
end

private def quiet_panel_move(answers : Bool = true) : Array(Int32)
  handed = [] of Int32
  Hotdish::Remote::PanelMove.exporter = ->(path : String, _passphrase : String) { File.write(path, Random::Secure.random_bytes(2_500_000)); nil }
  Hotdish::Remote::PanelMove.answer_check = ->(_url : String) { answers }
  Hotdish::Remote::PanelMove.handoff = -> { handed << 1; nil }
  Hotdish::Remote::PanelMove.answer_wait = 200.milliseconds
  Hotdish::Remote::PanelMove.answer_pause = 50.milliseconds
  Hotdish::Remote.panel_role = Hotdish::Role::Controller
  Hotdish::Jobs.wait_for_idle(5.seconds)
  handed
end

describe Hotdish::PanelInbox do
  it "takes chunks in order and hands back the bundle once the checksum matches" do
    inbox = Hotdish::PanelInbox.new(File.join(SpecSupport.tmpdir, "inbox"))
    data = Random::Secure.random_bytes(3000)
    id = "a" * 32
    inbox.start(id, 3000_i64).should eq(0)
    inbox.chunk(id, 0_i64, data[0, 1000]).should eq(1000)
    expect_raises(Hotdish::PanelInbox::Error, /has to start there/) { inbox.chunk(id, 2000_i64, data[2000, 1000]) }
    inbox.chunk(id, 0_i64, data[0, 1000]).should eq(1000)
    inbox.chunk(id, 1000_i64, data[1000, 2000]).should eq(3000)
    path = inbox.finish(id, Digest::SHA256.hexdigest(data))
    File.read(path).to_slice.should eq(data)
  end

  it "throws a bundle away when its checksum doesn't match" do
    dir = File.join(SpecSupport.tmpdir, "inbox")
    inbox = Hotdish::PanelInbox.new(dir)
    id = "b" * 32
    inbox.start(id, 4_i64)
    inbox.chunk(id, 0_i64, "abcd".to_slice)
    expect_raises(Hotdish::PanelInbox::Error, /sha256 is .*so it was thrown away/) { inbox.finish(id, "0" * 64) }
    Dir.children(dir).should be_empty
    expect_raises(Hotdish::PanelInbox::Error, /isn't a panel bundle id/) { inbox.start("../../etc", 4_i64) }
  end
end

describe "moving the panel onto a host" do
  it "packs the panel, sends it, starts it there, tells the hosts and hands over" do
    SpecSupport.remote_paths
    handed = quiet_panel_move
    rig = PanelRig.new
    rig.start
    Hotdish::Remote::PanelMove.refusal(rig.host_id, rig.registry, 0).should be_nil
    job_id = Hotdish::Remote::PanelMove.start(rig.host_id, "100.64.0.9", josh, rig.registry)
    job = finished(job_id)
    job.status.should eq("succeeded")
    rig.host.panel_installs.size.should eq(1)
    Hotdish::Remote::PanelMove.moved_to.should eq("rack")
    Hotdish::Remote::PanelMove.moved_url.should eq("https://100.64.0.9:8041")
    Hotdish::Remote::PanelMove.moving?.should be_false
    Hotdish::Settings.string("agent.public_url").should eq("https://100.64.0.9:8041")
    phases = Hotdish::Jobs.phases(job_id).map(&.phase)
    phases.should contain("Sending it to rack")
    phases.should contain("Telling your hosts")
    phases.last.should eq("Handing over")
    Hotdish::Settings.string(Hotdish::Remote::PanelMove::INCOMING).should eq("")
    SpecSupport.eventually(5.seconds) { handed.size == 1 }
  end

  it "leaves this panel in charge when the install fails" do
    SpecSupport.remote_paths
    handed = quiet_panel_move
    rig = PanelRig.new
    rig.start
    rig.host.panel_install_error = "systemd wouldn't start hotdish-panel.service"
    job = finished(Hotdish::Remote::PanelMove.start(rig.host_id, "100.64.0.9", josh, rig.registry))
    job.status.should eq("failed")
    job.error.to_s.should contain("systemd wouldn't start")
    job.log.should contain("this panel is still in charge, nothing moved")
    Hotdish::Remote::PanelMove.moved_to.should be_nil
    Hotdish::Remote::PanelMove.moving?.should be_false
    rig.host.panel_removed.should eq(0)
    handed.should be_empty
  end

  it "takes the new panel back off when the host stops answering during the install, and keeps the old address" do
    SpecSupport.remote_paths
    quiet_panel_move
    Hotdish::Settings.set("agent.public_url", "https://old.example.com:8041")
    rig = PanelRig.new
    rig.start
    rig.host.panel_install_lost = true
    job = finished(Hotdish::Remote::PanelMove.start(rig.host_id, "100.64.0.9", josh, rig.registry))
    job.status.should eq("failed")
    job.log.should contain("took the new panel back off rack")
    rig.host.panel_removed.should eq(1)
    Hotdish::Settings.string("agent.public_url").should eq("https://old.example.com:8041")
  end

  it "suggests an address that works for every kind of host address" do
    suggest = ->(address : String) { Hotdish::Remote::PanelMove.default_address(Hotdish::Remote::PanelMove::Target.new(2_i64, "rack", address)) }
    suggest.call("2001:db8::5").should eq("[2001:db8::5]:8041")
    suggest.call("[2001:db8::5]:22").should eq("[2001:db8::5]:8041")
    suggest.call("203.0.113.9:22").should eq("203.0.113.9:8041")
    suggest.call("https://rack.example.com:99").should eq("rack.example.com:8041")
    suggest.call("rack.example.com").should eq("rack.example.com:8041")
    suggest.call("").should eq("")
  end

  it "takes the new panel back off the host when it never answers" do
    SpecSupport.remote_paths
    handed = quiet_panel_move(answers: false)
    rig = PanelRig.new
    rig.start
    job = finished(Hotdish::Remote::PanelMove.start(rig.host_id, "100.64.0.9", josh, rig.registry))
    job.status.should eq("failed")
    job.error.to_s.should contain("didn't answer at https://100.64.0.9:8041")
    job.log.should contain("took the new panel back off rack")
    rig.host.panel_installs.size.should eq(1)
    rig.host.panel_removed.should eq(1)
    Hotdish::Remote::PanelMove.moved_to.should be_nil
    handed.should be_empty
  end

  it "refuses a bundle whose checksum doesn't match on the host" do
    SpecSupport.remote_paths
    quiet_panel_move
    rig = PanelRig.new
    rig.start
    id = "c" * 32
    rig.remote.start_panel_bundle(id, 5_i64).should eq(0)
    rig.remote.panel_bundle_chunk(id, 0_i64, "hello".to_slice).should eq(5)
    expect_raises(Hotdish::Host::Error, /sha256 is .*so it was thrown away/) { rig.remote.install_panel(id, "0" * 64, "secret", 8041) }
    rig.host.panel_installs.should be_empty
  end

  it "says why it can't move yet" do
    SpecSupport.remote_paths
    quiet_panel_move
    offline = SpecSupport.add_remote_host("shelf")
    registry = Hotdish::Remote::SessionRegistry.new
    Hotdish::Remote::PanelMove.refusal(offline, registry, 0).to_s.should contain("shelf isn't connected")
    registry.remotes[offline] = OldAgentRemote.new(offline, "shelf")
    Hotdish::Remote::PanelMove.refusal(offline, registry, 0).to_s.should contain("too old to take the panel")
    expect_raises(Hotdish::Remote::Error, /too old/) { Hotdish::Remote::PanelMove.start(offline, "100.64.0.9", josh, registry) }
    local = Hotdish.db.reader.query_one("SELECT id FROM hosts WHERE kind = 'local' LIMIT 1", as: Int64)
    Hotdish::Remote::PanelMove.refusal(local, registry, 0).to_s.should contain("already runs on this machine")
    rig = PanelRig.new("rack")
    rig.start
    Hotdish::Remote::PanelMove.refusal(rig.host_id, rig.registry, 2).to_s.should contain("2 jobs are still running")
    Hotdish::Remote.panel_role = Hotdish::Role::All
    SpecSupport.add_vm(local, "web01")
    Hotdish::Remote::PanelMove.refusal(rig.host_id, rig.registry, 0).to_s.should contain("This machine runs 1 VM itself")
    Hotdish::Remote.panel_role = Hotdish::Role::Controller
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::MOVED_TO, "rack")
    Hotdish::Remote::PanelMove.refusal(rig.host_id, rig.registry, 0).to_s.should contain("already moved to rack")
  ensure
    Hotdish::Settings.delete(Hotdish::Remote::PanelMove::MOVED_TO)
    Hotdish::Remote.panel_role = Hotdish::Role::All
  end

  it "finishes the move job and lets go of an empty local host when the new panel boots" do
    SpecSupport.remote_paths
    host = SpecSupport.add_remote_host("rack")
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (?, 'panel.move', 'running', '{}', 'josh')", host).last_insert_id
    local = Hotdish.db.reader.query_one("SELECT id FROM hosts WHERE kind = 'local' LIMIT 1", as: Int64)
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::INCOMING, job_id.to_s)
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::JOB, job_id.to_s)
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::FORGET_LOCAL, "1")
    Hotdish::Remote::PanelMove.adopt_on_boot
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded")
    job.log.should contain("the panel came up on its new machine")
    Hotdish::Remote::PanelMove.moving?.should be_false
    Hotdish.db.reader.query_one("SELECT accepts_new_vms FROM hosts WHERE id = ?", local, as: Int64).should eq(0)
    Hotdish::Settings.string(Hotdish::Remote::PanelMove::FORGET_LOCAL).should eq("")
  end
end
