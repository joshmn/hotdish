require "./support/http"

private def add_second_host : VMSpec::StubHost
  second = VMSpec::StubHost.new(2_i64, "pv2", 65536_i64, 0_i64)
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
  Hotdish::Hosts.register(second)
  VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
  second
end

private def vm_count : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").as(Int64)
end

describe "hosts that don't take new VMs" do
  before_each do
    WebHttp.setup
  end

  it "shows the host as not taking new VMs on the form, and a message when none are" do
    add_second_host
    Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
    html = WebBrowser.session.get("/vms/new").body
    html.should contain(%(<option value="1" disabled>local (not taking new VMs)</option>))
    html.should contain(%(<option value="2">pv2</option>))
    html.should_not contain("10.0.0.2 (10.0.0.0/")
    html.should contain(%(action="/vms"))
    Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 2")
    html = WebBrowser.session.get("/vms/new").body
    html.should contain("No host is taking new VMs right now.")
    html.should contain(%(href="/hosts"))
    html.should_not contain(%(action="/vms"))
  end

  it "refuses the web form for that host" do
    Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
    reply = WebBrowser.session.post("/vms", {"name" => "web01", "host_id" => "1", "vcpus" => "1", "ram" => "1G", "disk" => "10G"})
    reply.status.should eq(422)
    reply.body.should contain("local isn&#39;t taking new VMs. Turn on Accept new VMs on its Settings tab to use it.")
    vm_count.should eq(0)
  end

  it "refuses the API for that host" do
    Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
    reply = WebBrowser.token.post_json("/api/v1/vms", %({"name": "cli01", "host": "local", "ram": "1G", "disk": "10G", "vcpus": 1}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should eq("local isn't taking new VMs. Turn on Accept new VMs on its Settings tab to use it.")
    vm_count.should eq(0)
  end
end

describe "suggested vm names" do
  before_each do
    WebHttp.setup
  end

  it "fills in a suggested name on the new vm form and hands out another on request" do
    html = WebBrowser.session.get("/vms/new").body
    html.should match(/id="vm_name" name="name"[^>]* value="[a-z]+-[a-z]+"/)
    html.should contain(%(data-suggest-name="#vm_name"))
    reply = WebBrowser.session.get("/vms/new/name")
    reply.status.should eq(200)
    Hotdish::VMs::Names.valid?(reply.body).should be_true
  end
end
