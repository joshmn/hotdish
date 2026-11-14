require "./support/http"

private class WebPasswordHost < VMSpec::StubHost
  property passwords_ok = true
  getter set_passwords = [] of {String, String, String?}

  def sets_vm_passwords? : Bool
    @passwords_ok
  end

  def set_user_password(name : String, user : String, password_hash : String?) : Nil
    raise Hotdish::Host::Error.new(passwords_too_old) unless @passwords_ok
    raise Hotdish::Host::AgentUnavailable.new("agent is not answering") unless agent_alive
    @set_passwords << {name, user, password_hash}
  end
end

private def password_web : WebPasswordHost
  host = WebPasswordHost.new
  VMSpec.setup(host)
  VMSpec.seed_pool
  host
end

private def create_form(extra : Hash(String, String)) : Hash(String, String)
  {"name" => "web01", "vcpus" => "1", "ram" => "1G", "disk" => "10G", "ssh_keys_sent" => "1"}.merge(extra)
end

private def secrets_stored : String
  parts = [] of String
  Hotdish.db.reader.query_each("SELECT details FROM audit_log") { |rs| parts << rs.read(String) }
  Hotdish.db.reader.query_each("SELECT params || ' ' || log FROM jobs") { |rs| parts << rs.read(String) }
  Hotdish.db.reader.query_each("SELECT COALESCE(created_with, '') FROM vms") { |rs| parts << rs.read(String) }
  Hotdish.db.reader.query_each("SELECT value FROM settings") { |rs| parts << rs.read(String) }
  parts.join("\n")
end

private def running_vm(host : WebPasswordHost) : Hotdish::VMs::VM
  vm = WebHttp.vm("web01")
  host.add_domain("web01")
  vm
end

describe "VM password pages" do
  before_each { Hotdish::VMs::Password.rounds = 1000 }
  after_each { Hotdish::VMs::Password.rounds = Hotdish::VMs::Password::ROUNDS }

  it "offers no password, my own or generated on the new VM form, with ssh passwords off" do
    password_web
    html = WebBrowser.session.get("/vms/new").body
    html.should contain(%(id="vm_password_none" value="none" data-password-mode checked))
    html.should contain("No password, SSH keys only (recommended)")
    html.should contain("Set my own")
    html.should contain("Generate one")
    html.should contain("Console or Terminal tab when SSH isn't working")
    html.should contain("sudo still doesn't ask for one")
    html.should contain(%(name="ssh_password" value="true" data-password-ssh>))
    html.should contain("Allow SSH logins with this password")
    html.should contain("Bots try passwords on SSH all day")
  end

  it "shows a generated password once after create and keeps it out of everything stored" do
    host = password_web
    reply = WebBrowser.session.post("/vms", create_form({"password_mode" => "generate", "password" => "ignored-autofill"}))
    reply.status.should eq(200)
    reply.headers["Cache-Control"].should eq("no-store")
    password = reply.body.match(/id="vm_password_value" type="text" readonly value="([^"]+)"/).not_nil![1]
    password.should match(/\A[a-z2-9]{5}(-[a-z2-9]{5}){3}\z/)
    reply.body.should contain("Hot Dish doesn't keep a copy, so it can't show it again.")
    reply.body.should contain(%(data-copy="#vm_password_value"))
    reply.body.should contain("Creating web01.")
    reply.headers.get?("Set-Cookie").try(&.join(" ")).to_s.should_not contain(password)
    VMSpec.wait_idle
    hash = host.provisioned.first.password_hash.not_nil!
    Hotdish::VMs::Password.crypt(password, hash).should eq(hash)
    page = WebBrowser.session.get("/vms/web01?tab=settings&section=access").body
    page.should_not contain(password)
    page.should contain("Password last set on")
    stored = secrets_stored
    stored.should_not contain(password)
    stored.should_not contain(hash)
  end

  it "takes my own password, checks the second copy and never echoes it back" do
    host = password_web
    reply = WebBrowser.session.post("/vms", create_form({"password_mode" => "set", "password" => "hunter2hunter2", "password_confirm" => "hunter2hunter3"}))
    reply.status.should eq(422)
    reply.body.should contain("The two passwords don&#39;t match.")
    reply.body.should_not contain("hunter2hunter")
    reply.body.should contain(%(id="vm_password_set" value="set" data-password-mode checked))
    reply = WebBrowser.session.post("/vms", create_form({"password_mode" => "set", "password" => "hunter2hunter2", "password_confirm" => "hunter2hunter2", "ssh_password" => "true"}))
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01")
    VMSpec.wait_idle
    host.provisioned.first.ssh_password.should be_true
    secrets_stored.should_not contain("hunter2hunter2")
  end

  it "refuses ssh with a password when no password is picked" do
    password_web
    reply = WebBrowser.session.post("/vms", create_form({"password_mode" => "none", "ssh_password" => "true"}))
    reply.status.should eq(422)
    reply.body.should contain("SSH password login is on but no password is set.")
  end

  it "returns a generated password once from the API and takes a hash" do
    host = password_web
    reply = WebBrowser.token.post_json("/api/v1/vms", %({"name": "cli01", "ram": "1G", "disk": "10G", "vcpus": 1, "generate_password": true}))
    reply.status.should eq(201)
    reply.headers["Cache-Control"].should eq("no-store")
    password = reply.json["password"].as_s
    VMSpec.wait_idle
    Hotdish::VMs::Password.crypt(password, host.provisioned.last.password_hash.not_nil!).should eq(host.provisioned.last.password_hash)
    hash = Hotdish::VMs::Password.crypt("from mkpasswd", "$6$abcdefgh")
    reply = WebBrowser.token.post_json("/api/v1/vms", %({"name": "cli02", "ram": "1G", "disk": "10G", "vcpus": 1, "password_hash": #{hash.to_json}}))
    reply.status.should eq(201)
    reply.json["password"]?.should be_nil
    VMSpec.wait_idle
    host.provisioned.last.password_hash.should eq(hash)
    secrets_stored.should_not contain(password)
    secrets_stored.should_not contain(hash)
  end

  it "refuses a password plainly when the host's agent is too old" do
    host = password_web
    host.passwords_ok = false
    reply = WebBrowser.token.post_json("/api/v1/vms", %({"name": "cli01", "ram": "1G", "disk": "10G", "vcpus": 1, "password": "long enough here"}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should eq("update local first, its agent is too old to set passwords on VMs")
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
  end

  it "has a password section on the settings tab and a pointer on the console tab" do
    host = password_web
    running_vm(host)
    settings = WebBrowser.session.get("/vms/web01?tab=settings&section=access").body
    settings.should contain(%(id="password"))
    settings.should contain(%(action="/vms/web01/password"))
    settings.should contain(%(action="/vms/web01/password/remove"))
    settings.should contain("Remove password")
    console = WebBrowser.session.get("/vms/web01?tab=console").body
    console.should contain(%(href="/vms/web01?tab=settings&amp;section=access#password"))
  end

  it "resets with my own password, generates one shown once, and removes it" do
    host = password_web
    running_vm(host)
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/password", {"tab" => "settings", "password_mode" => "set", "password" => "brand new pass", "password_confirm" => "brand new pass"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01?tab=settings&section=access#password")
    hash = host.set_passwords.last[2].not_nil!
    Hotdish::VMs::Password.crypt("brand new pass", hash).should eq(hash)
    reply = browser.post("/vms/web01/password", {"tab" => "settings", "password_mode" => "generate"})
    reply.status.should eq(200)
    reply.headers["Cache-Control"].should eq("no-store")
    generated = reply.body.match(/readonly value="([^"]+)"/).not_nil![1]
    Hotdish::VMs::Password.crypt(generated, host.set_passwords.last[2].not_nil!).should eq(host.set_passwords.last[2])
    reply.body.should contain(%(href="/vms/web01?tab=settings&amp;section=access"))
    reply = browser.post("/vms/web01/password/remove", {"tab" => "settings"})
    reply.status.should eq(302)
    host.set_passwords.last[2].should be_nil
    browser.get("/vms/web01?tab=settings&section=access").body.should contain("Password removed on")
    stored = secrets_stored
    ["brand new pass", generated, hash].each { |secret| stored.should_not contain(secret) }
  end

  it "says plainly when the VM is off or its guest agent isn't answering" do
    host = password_web
    running_vm(host)
    host.power("web01", Hotdish::HostTypes::PowerAction::ForceOff)
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/password", {"tab" => "settings", "section" => "access", "password_mode" => "generate"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01?tab=settings&section=access")
    browser.cookie.should_not be_nil
    reply.headers.get?("Set-Cookie").to_s.should contain("isn%27t+running")
    host.power("web01", Hotdish::HostTypes::PowerAction::Start)
    host.agent_alive = false
    api = WebBrowser.token.post_json("/api/v1/vms/web01/password", %({"password": "brand new pass"}))
    api.status.should eq(409)
    api.json["error"].as_s.should contain("guest agent on web01 isn't answering")
  end

  it "resets and removes through the API" do
    host = password_web
    running_vm(host)
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/password", %({"generate_password": true}))
    reply.status.should eq(200)
    password = reply.json["password"].as_s
    Hotdish::VMs::Password.crypt(password, host.set_passwords.last[2].not_nil!).should eq(host.set_passwords.last[2])
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/password", %({"password": "short"}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should contain("at least 8")
    WebBrowser.token.post_json("/api/v1/vms/web01/password/remove", "{}").json["ok"].as_bool.should be_true
    host.set_passwords.last[2].should be_nil
  end
end
