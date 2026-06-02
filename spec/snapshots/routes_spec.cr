require "./support"

class NoAgentHost < Hotdish::FakeHost
  def agent_ping(name : String) : Bool
    false
  end
end

describe "snapshot routes" do
  describe "the snapshots tab" do
    it "shows the explanation, the form and the existing snapshots" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      SnapshotSpec.sampled("web01", Hotdish::HostTypes::DomainState::Running)
      host.add_snapshot("web01", SnapshotSpec::FIRST, "before the upgrade <b>", 1_796_126_400_i64, 2_097_152_i64)
      body = WebBrowser.session.get("/vms/web01?tab=snapshots").body
      body.should contain("A snapshot saves this VM's disk so you can roll back after a risky change. Snapshots stay on the same host as the VM, so they don't replace backups.")
      body.should contain(SnapshotSpec::FIRST)
      body.should contain("before the upgrade &lt;b&gt;")
      body.should contain("2 MB")
      body.should contain("Take snapshot")
      body.should contain("The guest agent is answering")
      body.should contain("If web01 is running, it's powered off without a clean shutdown and started again as it was at")
      body.should contain("Anything changed since is lost.")
      body.should contain("id=\"modal_revert_#{SnapshotSpec::FIRST}\"")
      body.should contain("data-confirm-name=\"web01\"")
      body.should contain("Snapshots</a>")
    end

    it "says plainly when the filesystem will not be frozen" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      SnapshotSpec.sampled("web01", Hotdish::HostTypes::DomainState::ShutOff)
      WebBrowser.session.get("/vms/web01?tab=snapshots").body.should contain("web01 is off, so this snapshot is clean.")
    end

    it "warns when the guest agent is not answering on a running vm" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      SnapshotSpec.sampled("web01", Hotdish::HostTypes::DomainState::Running)
      Hotdish::Hosts.clear
      Hotdish::Hosts.register(NoAgentHost.new(1_i64, "local", 0.0, 3))
      WebBrowser.session.get("/vms/web01?tab=snapshots").body.should contain("Hot Dish can't pause disk writes first")
    end

    it "shows an empty state, and the limit message with the button off at five" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      browser = WebBrowser.session
      browser.get("/vms/web01?tab=snapshots").body.should contain("No snapshots yet.")
      5.times { |index| host.add_snapshot("web01", "hd-2026120112000#{index}Z") }
      body = browser.get("/vms/web01?tab=snapshots").body
      body.should contain("web01 already has 5 snapshots. Delete one first.")
      body.should match(/<button class="btn btn-primary" type="submit" disabled>Take snapshot/)
    end

    it "does not offer a rollback on a protected vm" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01", locked: true)
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      body = WebBrowser.session.get("/vms/web01?tab=snapshots").body
      body.should_not contain("id=\"modal_revert_")
      body.should contain("modal_delete_snapshot_#{SnapshotSpec::FIRST}")
    end

    it "shows a warning instead of the list when the host cannot answer" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      Hotdish::Hosts.clear
      body = WebBrowser.session.get("/vms/web01?tab=snapshots").body
      body.should contain("alert-warning")
    end
  end

  describe "html actions" do
    it "takes a snapshot and goes back to the tab" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      reply = WebBrowser.session.post("/vms/web01/snapshots", {"description" => "pre deploy", "tab" => "snapshots"})
      reply.status.should eq(302)
      reply.location.should eq("/vms/web01?tab=snapshots")
      host.snapshots("web01").map(&.description).should eq(["pre deploy"])
    end

    it "refuses a post without a csrf token" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      WebBrowser.session.post("/vms/web01/snapshots", {"description" => "x"}, with_csrf: false).status.should eq(403)
      host.snapshots("web01").should be_empty
    end

    it "sends the user back with the limit message" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      5.times { |index| host.add_snapshot("web01", "hd-2026120112000#{index}Z") }
      browser = WebBrowser.session
      reply = browser.post("/vms/web01/snapshots", {"description" => "x", "tab" => "snapshots"})
      reply.status.should eq(302)
      reply.location.should eq("/vms/web01?tab=snapshots")
      host.snapshots("web01").size.should eq(5)
    end

    it "rolls back only with the typed name" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      browser = WebBrowser.session
      browser.post("/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", {"confirm_name" => "nope", "tab" => "snapshots"}).status.should eq(302)
      Hotdish::Jobs.recent(1).should be_empty
      browser.post("/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", {"confirm_name" => "web01", "tab" => "snapshots"}).status.should eq(302)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.snapshots("web01").map(&.name).should eq([SnapshotSpec::FIRST])
    end

    it "deletes a snapshot" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      reply = WebBrowser.session.post("/vms/web01/snapshots/#{SnapshotSpec::FIRST}/delete", {"tab" => "snapshots"})
      reply.status.should eq(302)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.snapshots("web01").should be_empty
    end

    it "shows the not found page for an unknown vm" do
      SnapshotSpec.setup
      WebBrowser.session.post("/vms/ghost/snapshots", {"description" => "x"}).body.should contain("VM not found")
    end
  end

  describe "json api" do
    it "lists snapshots" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST, "one", 1_796_126_400_i64, 10_i64)
      reply = WebBrowser.token("read").get("/api/v1/vms/web01/snapshots")
      reply.status.should eq(200)
      row = reply.json["snapshots"][0]
      row["name"].as_s.should eq(SnapshotSpec::FIRST)
      row["description"].as_s.should eq("one")
      row["created_at"].as_i64.should eq(1_796_126_400_i64)
      row["disk_bytes"].as_i64.should eq(10_i64)
      row["domain_state"].as_s.should eq("running")
    end

    it "creates a snapshot and answers 201" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      reply = WebBrowser.token.post_json("/api/v1/vms/web01/snapshots", %({"description": "from the cli"}))
      reply.status.should eq(201)
      reply.json["snapshot"]["description"].as_s.should eq("from the cli")
      reply.json["job_id"].as_i64.should be > 0
      host.snapshots("web01").size.should eq(1)
    end

    it "answers 202 with a job when the snapshot takes a while" do
      host = SnapshotSpec.setup(1.0)
      Hotdish::Snapshots::Service.sync_wait = 1.millisecond
      WebHttp.vm("web01")
      reply = WebBrowser.token.post_json("/api/v1/vms/web01/snapshots", "{}")
      reply.status.should eq(202)
      reply.json["job_id"].as_i64.should be > 0
      Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
      host.snapshots("web01").size.should eq(1)
    end

    it "answers 409 at the limit, 422 for a long description and 404 for an unknown vm" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      browser = WebBrowser.token
      browser.post_json("/api/v1/vms/web01/snapshots", %({"description": "#{"a" * 201}"})).status.should eq(422)
      5.times { |index| host.add_snapshot("web01", "hd-2026120112000#{index}Z") }
      reply = browser.post_json("/api/v1/vms/web01/snapshots", "{}")
      reply.status.should eq(409)
      reply.json["error"].as_s.should eq("web01 already has 5 snapshots. Delete one first.")
      browser.post_json("/api/v1/vms/ghost/snapshots", "{}").status.should eq(404)
    end

    it "refuses writes from a read token" do
      SnapshotSpec.setup
      WebHttp.vm("web01")
      WebBrowser.token("read").post_json("/api/v1/vms/web01/snapshots", "{}").status.should eq(403)
    end

    it "needs the typed name to roll back and answers 202 with a job" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      browser = WebBrowser.token
      browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", %({"confirm_name": "web02"})).status.should eq(422)
      browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", "{}").status.should eq(422)
      host.snapshots("web01").size.should eq(2)
      reply = browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", %({"confirm_name": "web01"}))
      reply.status.should eq(202)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.snapshots("web01").map(&.name).should eq([SnapshotSpec::FIRST])
      browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::SECOND}/revert", %({"confirm_name": "web01"})).status.should eq(404)
    end

    it "refuses a rollback on a protected vm with 409" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01", locked: true)
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      WebBrowser.token.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::FIRST}/revert", %({"confirm_name": "web01"})).status.should eq(409)
    end

    it "deletes with 202 and 404s for a snapshot that is not there" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      browser = WebBrowser.token
      browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::SECOND}/delete", "{}").status.should eq(404)
      reply = browser.post_json("/api/v1/vms/web01/snapshots/#{SnapshotSpec::FIRST}/delete", "{}")
      reply.status.should eq(202)
      Hotdish::Jobs.wait_for_idle(5.seconds).should be_true
      host.snapshots("web01").should be_empty
    end

    it "answers 409 when the host is not connected" do
      SnapshotSpec.setup
      WebHttp.vm("web01")
      Hotdish::Hosts.clear
      WebBrowser.token.get("/api/v1/vms/web01/snapshots").status.should eq(409)
    end
  end
end
