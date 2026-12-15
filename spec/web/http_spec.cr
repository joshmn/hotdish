require "./support/http"

module Hotdish
  module Web
    module Controllers
      class ExceptionProbeController < Controller
        class ProbeError < Exception
        end

        def show : String
          raise ProbeError.new("boom")
        end
      end
    end
  end
end

describe "vm web over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "refuses a session POST without a CSRF token" do
    WebHttp.vm("web01")
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/notes", {"notes" => "hi"}, with_csrf: false)
    reply.status.should eq(403)
    Hotdish::VMs::Repo.find_by_name!("web01").notes.should eq("")
    browser.post("/vms/web01/notes", {"notes" => "hi"}).status.should eq(302)
    Hotdish::VMs::Repo.find_by_name!("web01").notes.should eq("hi")
  end

  it "refuses writes from a read token and allows reads" do
    WebHttp.vm("web01")
    browser = WebBrowser.token("read")
    browser.get("/api/v1/vms").status.should eq(200)
    reply = browser.post_json("/api/v1/vms/web01/stop", "{}")
    reply.status.should eq(403)
    reply.json["error"].as_s.should contain("read only")
  end

  it "needs the typed name to delete and returns 422 without it" do
    WebHttp.vm("web01")
    browser = WebBrowser.token
    reply = browser.post_json("/api/v1/vms/web01/delete", %({"confirm_name": "nope"}))
    reply.status.should eq(422)
    Hotdish::VMs::Repo.find_by_name?("web01").should_not be_nil
    browser.post_json("/api/v1/vms/web01/delete", %({"name": "web01"})).status.should eq(422)
  end

  it "previews what a delete removes and keeps" do
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, started_at, finished_at) VALUES (1, ?, 'web01', 'manual', 'p1', 'succeeded', 2048, 100, 160)", vm.id)
    reply = WebBrowser.session.get("/api/v1/vms/web01/delete-preview")
    reply.status.should eq(200)
    reply.json["name"].as_s.should eq("web01")
    reply.json["disks"][0]["size_gb"].as_i.should eq(vm.disk_gb)
    reply.json["backups"]["count"].as_i.should eq(1)
    reply.json["backups"]["bytes"].as_i.should eq(2048)
    reply.json["backups"]["newest_at"].as_i.should eq(160)
    Hotdish::VMs::Repo.find_by_name?("web01").should_not be_nil
  end

  it "needs the typed name to clean up a failed VM" do
    WebHttp.vm("web01", "failed")
    browser = WebBrowser.session
    browser.post("/vms/web01/cleanup", {"confirm_name" => "wrong"}).status.should eq(302)
    Hotdish::VMs::Repo.find_by_name?("web01").should_not be_nil
    browser.get("/vms/web01").body.should contain("modal_cleanup")
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/cleanup", %({"confirm_name": "wrong"}))
    reply.status.should eq(422)
  end

  it "answers 409 for a protected VM" do
    WebHttp.vm("web01", locked: true)
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/delete", %({"confirm_name": "web01"}))
    reply.status.should eq(409)
    Hotdish::VMs::Repo.find_by_name?("web01").should_not be_nil
  end

  it "creates a VM from a CLI shaped JSON body" do
    browser = WebBrowser.token
    reply = browser.post_json("/api/v1/vms", %({"name": "cli01", "ram": "1G", "disk": "10G", "vcpus": 1, "ssh_key_ids": [], "protected": false}))
    reply.status.should eq(201)
    reply.json["vm"]["name"].as_s.should eq("cli01")
    reply.json["job_id"].as_i64.should be > 0
    reply.json["vm"]["ram_mb"].as_i.should eq(1024)
    VMSpec.wait_idle
  end

  it "rejects malformed JSON with a 4xx and a JSON error" do
    reply = WebBrowser.token.post_json("/api/v1/vms", "{not json")
    reply.status.should eq(400)
    reply.json["error"].as_s.should_not be_empty
    WebHttp.vm("web01")
    WebBrowser.token.post_json("/api/v1/vms/web01/exec", "[").status.should eq(400)
    WebBrowser.session.post_json("/api/v1/vms/web01/notes", "{oops").status.should eq(400)
  end

  it "returns a JSON 404 for an unknown VM and an HTML 404 page for the browser" do
    reply = WebBrowser.token.get("/api/v1/vms/ghost")
    reply.status.should eq(404)
    reply.json["error"].as_s.should contain("ghost")
    WebBrowser.token.post_json("/api/v1/vms/ghost/start", "{}").status.should eq(404)
    page = WebBrowser.session.get("/vms/ghost")
    page.status.should eq(404)
    page.body.should contain("VM not found")
    WebBrowser.session.get("/jobs/9999").status.should eq(404)
    WebBrowser.session.get("/scripts/9999/edit").status.should eq(404)
  end

  it "keeps a route's own error body and shows the page for unknown paths" do
    WebBrowser.token.get("/api/v1/vms/ghost").headers["Content-Type"].should contain("application/json")
    page = WebBrowser.session.get("/nothing-lives-here")
    page.status.should eq(404)
    page.body.should contain("Page not found")
    api = WebBrowser.token.get("/api/v1/nothing-lives-here")
    api.status.should eq(404)
    api.body.should eq("not found")
  end

  it "shows the broken page when a route raises" do
    Amber::Server.router.draw :web do
      get "/spec/raises", Hotdish::Web::Controllers::ExceptionProbeController, :show
    end
    reply = WebBrowser.session.get("/spec/raises")
    reply.status.should eq(500)
    reply.body.should contain("That page broke")
    reply.body.should_not contain("boom")
  end

  it "answers 409 when the guest agent is dead" do
    WebHttp.vm("web01")
    stub = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    stub.add_domain("web01")
    stub.agent_alive = false
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/exec", %({"command": "uptime"}))
    reply.status.should eq(409)
    reply.json["error"].as_s.should_not be_empty
  end

  it "caps the command size" do
    WebHttp.vm("web01")
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/exec", {command: "a" * 20_000}.to_json)
    reply.status.should eq(422)
    reply.json["error"].as_s.should contain("16 KB")
  end

  it "sends a no-js run back to the setup section with a flash" do
    WebHttp.vm("web01")
    stub = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    stub.add_domain("web01")
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/run", {"command" => "uptime", "tab" => "settings", "section" => "setup"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01/settings/setup#run-command")
  end

  it "starts a job for saved scripts and sends the browser to it" do
    WebHttp.vm("web01")
    stub = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    stub.add_domain("web01")
    rails = Hotdish::VMs::Scripts.create("rails", "echo hi", VMSpec.actor)
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/run-scripts", {"script_ids[]" => rails.id.to_s, "tab" => "settings", "section" => "setup"})
    reply.status.should eq(302)
    reply.location.not_nil!.should match(/\A\/jobs\/\d+\z/)
    VMSpec.wait_idle
    job = Hotdish::Jobs.recent(1).first
    job.kind.should eq("vm.run_scripts")
    job.status.should eq("succeeded")
    browser.get("/jobs/#{job.id}").status.should eq(200)
    browser.get("/vms/web01/settings/setup").body.should contain("rails")
  end

  it "sends the browser back to the setup section when no script is picked" do
    WebHttp.vm("web01")
    reply = WebBrowser.session.post("/vms/web01/run-scripts", {"tab" => "settings", "section" => "setup"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01/settings/setup")
    Hotdish::Jobs.recent(1).should be_empty
  end

  it "runs saved scripts over the API" do
    WebHttp.vm("web01")
    stub = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    stub.add_domain("web01")
    Hotdish::VMs::Scripts.create("rails", "echo hi", VMSpec.actor)
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/run-scripts", %({"script_ids": ["rails"]}))
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    VMSpec.wait_idle
    stub.add_domain("web01", Hotdish::HostTypes::DomainState::ShutOff)
    WebBrowser.token.post_json("/api/v1/vms/web01/run-scripts", %({"script_ids": ["rails"]})).status.should eq(409)
  end

  it "sends old tab urls, aliases and moved tabs to their paths for good" do
    WebHttp.vm("web01")
    browser = WebBrowser.session
    {
      "/vms/web01?tab=bandwidth&month=2026-11" => "/vms/web01/monitoring?month=2026-11#bandwidth",
      "/vms/web01/bandwidth?month=2026-11"     => "/vms/web01/monitoring?month=2026-11#bandwidth",
      "/vms/web01?tab=charts&range=6h"         => "/vms/web01/monitoring?range=6h",
      "/vms/web01/charts?range=6h"             => "/vms/web01/monitoring?range=6h",
      "/vms/web01?tab=monitoring"              => "/vms/web01/monitoring",
      "/vms/web01?tab=backups"                 => "/vms/web01/protect",
      "/vms/web01/snapshots"                   => "/vms/web01/protect",
      "/vms/web01/history"                     => "/vms/web01",
      "/vms/web01/overview"                    => "/vms/web01",
      "/vms/web01?tab=run"                     => "/vms/web01/settings/setup",
      "/vms/web01/run"                         => "/vms/web01/settings/setup",
      "/vms/web01?tab=settings"                => "/vms/web01/settings",
      "/vms/web01?tab=settings&section=access" => "/vms/web01/settings/access",
      "/vms/web01/settings/details"            => "/vms/web01/settings",
      "/vms/web01?tab=nope"                    => "/vms/web01",
    }.each do |from, to|
      reply = browser.get(from)
      reply.status.should eq(301)
      reply.headers["Location"].should eq(to)
    end
    ["/vms/web01/nope", "/vms/web01/settings/nope"].each do |path|
      missing = browser.get(path)
      missing.status.should eq(404)
      missing.body.should contain("have that page")
    end
    access = browser.get("/vms/web01/settings/access")
    access.status.should eq(200)
    access.body.should contain(%(<a class="nav-link active" href="/vms/web01/settings/access" aria-current="page">Access</a>))
    access.body.should contain(%(<a class="nav-link active" href="/vms/web01/settings" aria-current="page">Settings</a>))
    ["/vms/web01/terminal", "/vms/web01/vnc", "/vms/web01/move", "/vms/web01/snapshot-schedule"].each do |path|
      browser.get(path).body.should_not contain("have that page")
    end
    charts = browser.get("/vms/web01/monitoring")
    charts.status.should eq(200)
    charts.body.should contain(%(<section id="bandwidth">))
    charts.body.should contain("data-bandwidth-chart")
    charts.body.should contain("data-vm-charts")
    charts.body.should_not contain(">Bandwidth</a>")
  end

  it "does not write to the database on GET" do
    WebHttp.vm("web01")
    browser = WebBrowser.session
    before = WebHttp.table_counts
    ["/", "/vms", "/vms/new", "/vms/web01", "/vms/web01/monitoring", "/vms/web01/console", "/vms/web01/settings/setup",
     "/vms/web01/protect", "/vms/web01/settings", "/vms/web01/settings/access", "/vms/web01/network", "/jobs", "/scripts", "/scripts/new",
     "/system/network", "/system/drift", "/api/v1/vms", "/api/v1/vms/web01", "/api/v1/vms/web01/delete-preview", "/api/v1/ips", "/api/v1/scripts", "/api/v1/drift", "/api/v1/jobs"].each do |path|
      browser.get(path).status.should eq(200)
    end
    WebHttp.table_counts.should eq(before)
  end

  it "refuses to adopt a domain with a bad name" do
    stub = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    stub.add_domain("Bad_Name")
    browser = WebBrowser.session
    reply = browser.post("/system/drift/adopt", {"name" => "Bad_Name", "host_id" => "1"})
    reply.status.should eq(302)
    reply.location.should eq("/system/drift")
    Hotdish::VMs::Repo.find_by_name?("Bad_Name").should be_nil
    api = WebBrowser.token.post_json("/api/v1/drift/adopt", %({"name": "Bad_Name", "host_id": 1}))
    api.status.should eq(422)
  end

  it "adds IP addresses for a host from the Network page and keeps the old host route working" do
    browser = WebBrowser.session
    start = Hotdish::VMs::IpPool.free_count(1_i64)
    page = browser.get("/system/network?host=1")
    page.status.should eq(200)
    page.body.should contain(%(<option value="1" selected>))
    reply = browser.post("/system/network/addresses", {"host_id" => "1", "addresses" => "203.0.113.10-11", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"})
    reply.status.should eq(302)
    reply.location.should eq("/system/network")
    Hotdish::VMs::IpPool.free_count(1_i64).should eq(start + 2)
    refused = browser.post("/system/network/addresses", {"host_id" => "1", "addresses" => "nope", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"})
    refused.status.should eq(422)
    refused.body.should contain(%(<div class="collapse mb-5 show" id="add_addresses">))
    refused.body.should contain("nope")
    browser.post("/system/network/addresses", {"host_id" => "999", "addresses" => "203.0.113.20", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"}).status.should eq(422)
    old = browser.post("/hosts/1/ips", {"addresses" => "203.0.113.30", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"})
    old.status.should eq(302)
    old.location.should eq("/hosts/1/ips")
    Hotdish::VMs::IpPool.free_count(1_i64).should eq(start + 3)
    bad = browser.post("/hosts/1/ips", {"addresses" => "nope", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"})
    bad.status.should eq(302)
    bad.location.should eq("/system/network?host=1")
    id = Hotdish.db.reader.query_one("SELECT id FROM ips WHERE address = '203.0.113.30'", as: Int64)
    removed = browser.post("/hosts/1/ips/#{id}/remove", {"back" => "/system/network"})
    removed.location.should eq("/system/network")
    Hotdish::VMs::IpPool.free_count(1_i64).should eq(start + 2)
  end

  it "encodes VM names in links" do
    Hotdish::Web::Presenters::VMPresenter.path("a b/c").should eq("/vms/a%20b%2Fc")
    Hotdish::Web::Presenters::VMPresenter.path("web01", "/run").should eq("/vms/web01/run")
  end

  it "takes a host name or an ID on the host networking API" do
    start = Hotdish::VMs::IpPool.free_count(1_i64)
    name = Hotdish.db.reader.query_one("SELECT name FROM hosts WHERE id = 1", as: String)
    browser = WebBrowser.token
    added = browser.post_json("/api/v1/hosts/#{name}/ips", {addresses: "203.0.113.40", gateway: "203.0.113.1", dns: "1.1.1.1"}.to_json)
    added.status.should eq(201)
    added.json["added"].as_i.should eq(1)
    Hotdish::VMs::IpPool.free_count(1_i64).should eq(start + 1)
    id = Hotdish.db.reader.query_one("SELECT id FROM ips WHERE address = '203.0.113.40'", as: Int64)
    browser.post_json("/api/v1/hosts/#{name}/ips/#{id}/remove", "{}").status.should eq(200)
    Hotdish::VMs::IpPool.free_count(1_i64).should eq(start)
    browser.post_json("/api/v1/hosts/nope/ips", {addresses: "203.0.113.41", gateway: "203.0.113.1", dns: "1.1.1.1"}.to_json).status.should eq(404)
  end
end
