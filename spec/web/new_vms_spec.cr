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
    html.should match(/id="vm_host_1" value="1"[^>]* disabled/)
    html.should contain(%(data-host-info>Not taking new VMs</span>))
    html.should match(/id="vm_host_2" value="2"(?![^>]* disabled)/)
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

describe "the new VM page's image note" do
  before_each do
    WebHttp.setup
  end

  it "says the system is already on the picked host when the host has it cached" do
    Hotdish::VMs::CachedImages.store(1_i64, Hotdish::VMs::Systems.offered.map(&.id))
    html = WebBrowser.session.get("/vms/new").body
    html.should match(/data-os-note>[^<]+ is already on local, so there&#39;s no download wait\.</)
    html.should contain(%(data-os-cache="))
    html.should contain(%(data-host-names="{&quot;1&quot;:&quot;local&quot;}"))
  end

  it "says the host has to download it when the host doesn't have it" do
    Hotdish::VMs::CachedImages.store(1_i64, [] of String)
    html = WebBrowser.session.get("/vms/new").body
    html.should match(/data-os-note>The first VM using [^<]+ on local waits while the host downloads it\.</)
  end

  it "falls back to the general line when the host hasn't been checked yet" do
    html = WebBrowser.session.get("/vms/new").body
    html.should match(/data-os-note>The first VM to use [^<]+ on a host waits while that host downloads it\.</)
  end

  it "picks the host from ?host= by id or name" do
    add_second_host
    WebBrowser.session.get("/vms/new?host=2").body.should match(/id="vm_host_2" value="2"[^>]* checked/)
    WebBrowser.session.get("/vms/new?host=pv2").body.should match(/id="vm_host_2" value="2"[^>]* checked/)
    WebBrowser.session.get("/vms/new?host=nope").body.should match(/id="vm_host_auto" value=""[^>]* checked/)
  end
end

describe "new vm size choices" do
  it "offers the sizes of existing VMs, smallest first, then the standard sizes" do
    WebHttp.setup
    [{"db01", 4, 8192, 100}, {"web01", 2, 2048, 20}, {"web02", 2, 2048, 20}].each_with_index do |(name, cpus, ram, disk), index|
      Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, ?, ?, ?, 'ready')", name, "52:54:00:00:01:0#{index}", cpus, ram, disk)
    end
    choices = Hotdish::Web::Presenters::VMPresenter.size_choices
    choices.map(&.label).should eq(["Same as web01", "Same as db01", "Small", "Medium", "Large"])
    choices.first.option_text.should eq("2 vCPU, 2 GB, 20 GB (same as web01 and web02)")
    choices[2].option_text.should eq("Small: 1 vCPU, 2 GB, 20 GB")
    Hotdish::Web::Presenters::VMPresenter.size_preset("4", "8G", "100G", choices).should eq("same-1")
    html = WebBrowser.session.get("/vms/new").body
    html.should contain(%(<optgroup label="Same as a VM you have">))
    html.should contain(%(<optgroup label="Standard sizes">))
  end

  it "offers only the standard sizes when there are no VMs" do
    WebHttp.setup
    Hotdish.db.writer.exec("DELETE FROM vms")
    Hotdish::Web::Presenters::VMPresenter.size_choices.map(&.key).should eq(["small", "medium", "large"])
  end
end

describe "adding an SSH key from the new VM form" do
  before_each do
    WebHttp.setup
  end

  it "offers the key fields without posting them with the VM" do
    html = WebBrowser.session.get("/vms/new").body
    html.should contain("No SSH keys yet. Add one here")
    html.should contain("Public key")
    html.should_not contain(%(name="public_key"))
  end

  it "saves the key from a signed-in browser and lists it on the form" do
    Hotdish::Shell.runner.as(SpecSupport::FakeRunner).on("ssh-keygen", ["-lf", "-"], stdout: "256 SHA256:onthefly laptop (ED25519)")
    browser = WebBrowser.session
    reply = browser.post_json("/api/v1/ssh-keys", %({"name": "laptop", "public_key": "ssh-ed25519 AAAA laptop"}))
    reply.status.should eq(201)
    id = reply.json["ssh_key"]["id"].as_i64
    reply.json["ssh_key"]["name"].as_s.should eq("laptop")
    reply.json["ssh_key"]["fingerprint"].as_s.should eq("SHA256:onthefly")
    browser.get("/vms/new").body.should match(/name="ssh_key_ids\[\]" value="#{id}"[^>]* checked/)
    again = browser.post_json("/api/v1/ssh-keys", %({"name": "desktop", "public_key": "ssh-ed25519 AAAA laptop"}))
    again.status.should eq(422)
    again.json["error"].as_s.should contain("already added as laptop")
  end
end
