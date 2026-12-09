require "./support/host_browser"
require "../../src/hotdish/remote/panel_move"

describe "the move the panel pages" do
  it "lists hosts to move the panel onto and keeps the manual steps folded away" do
    SpecSupport.add_remote_host("rack")
    page = HostIntakeBrowser.session.get("/hosts/move").body
    page.should contain("Add the new machine as a host first, then move the panel onto it here.")
    page.should contain("rack")
    page.should contain("Not connected")
    page.should contain("<summary class=\"mb-3\">Do it by hand</summary>")
    page.should contain("Tell hosts")
  end

  it "explains a move and refuses one that can't happen yet" do
    id = SpecSupport.add_remote_host("rack")
    Hotdish.db.writer.exec("UPDATE hosts SET address = '100.64.0.9' WHERE id = ?", id)
    browser = HostIntakeBrowser.session
    page = browser.get("/hosts/#{id}/panel-move").body
    page.should contain("Move the panel to rack")
    page.should contain("Your VMs keep running the whole time.")
    page.should contain("rack isn&#39;t connected. The panel can only move to a host that&#39;s online.")
    page.should contain(%(value="100.64.0.9:8041"))
    page.should contain(%(type="submit" disabled>Move the panel to rack</button>))
    refused = browser.post("/hosts/#{id}/panel-move", {"address" => "100.64.0.9"})
    refused.status.should eq(422)
    refused.body.should contain("rack isn&#39;t connected")
    browser.get("/hosts/1/panel-move").status.should eq(404)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'panel.move'", as: Int64).should eq(0)
  end

  it "pauses changes while the panel moves" do
    id = SpecSupport.add_remote_host("rack")
    job = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (?, 'panel.move', 'running', '{}', 'josh')", id).last_insert_id
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::JOB, job.to_s)
    browser = HostIntakeBrowser.session
    blocked = browser.post("/hosts/move", {"address" => "203.0.113.10"})
    blocked.status.should eq(409)
    blocked.body.should contain("the panel is moving to another machine")
    page = browser.get("/hosts/move").body
    page.should contain("The panel is moving now.")
    page.should contain(%(href="/jobs/#{job}"))
  ensure
    Hotdish::Settings.delete(Hotdish::Remote::PanelMove::JOB)
  end

  it "shows only where the panel went once it moved" do
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::MOVED_TO, "rack")
    Hotdish::Settings.set(Hotdish::Remote::PanelMove::MOVED_URL, "https://100.64.0.9:8041")
    browser = HostIntakeBrowser.session
    page = browser.get("/hosts")
    page.status.should eq(200)
    page.body.should contain("This panel moved")
    page.body.should contain("Hot Dish now runs on <strong>rack</strong>")
    page.body.should contain("https://100.64.0.9:8041")
    browser.post("/hosts/move", {"address" => "x"}).status.should eq(409)
    browser.get("/api/v1/hosts").body.should eq("this panel moved to rack")
  ensure
    Hotdish::Settings.delete(Hotdish::Remote::PanelMove::MOVED_TO)
    Hotdish::Settings.delete(Hotdish::Remote::PanelMove::MOVED_URL)
  end
end
