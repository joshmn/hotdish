require "./support/http"
require "../../src/hotdish/web/routes/search"

Hotdish::Web::Routes::Search.draw

module SearchSpec
  def self.group(reply : WebBrowser::Reply, key : String) : Array(JSON::Any)
    found = reply.json["groups"].as_a.find { |group| group["key"].as_s == key }
    found ? found["results"].as_a : [] of JSON::Any
  end

  def self.titles(reply : WebBrowser::Reply, key : String) : Array(String)
    group(reply, key).map(&.["title"].as_s)
  end

  def self.give_ip(vm : Hotdish::VMs::VM, address : String) : Nil
    Hotdish.db.writer.exec("UPDATE ips SET vm_id = ?, state = 'used', is_primary = 1 WHERE address = ?", vm.id, address)
  end

  def self.search(term : String, browser : WebBrowser = WebBrowser.session) : WebBrowser::Reply
    browser.get("/api/v1/search?q=#{URI.encode_www_form(term)}")
  end
end

describe "search endpoint" do
  before_each do
    WebHttp.setup
  end

  it "needs a signed in user" do
    reply = WebBrowser.new.get("/api/v1/search?q=web")
    reply.status.should eq(401)
    reply.json["error"].as_s.should_not be_empty
  end

  it "works for a read only token" do
    WebHttp.vm("web01")
    reply = SearchSpec.search("web", WebBrowser.token("read"))
    reply.status.should eq(200)
    SearchSpec.titles(reply, "vms").should eq(["web01"])
  end

  it "finds VMs by name with their actions and host" do
    WebHttp.vm("web01")
    WebHttp.vm("db01")
    reply = SearchSpec.search("web")
    reply.status.should eq(200)
    reply.headers["Content-Type"].should contain("application/json")
    results = SearchSpec.group(reply, "vms")
    results.map(&.["title"].as_s).should eq(["web01"])
    urls = results.first["actions"].as_a.map(&.["url"].as_s)
    urls.should eq(["/vms/web01", "/vms/web01/terminal", "/vms/web01/vnc", "/vms/web01?tab=backups"])
    results.first["related"][0]["rows"][0]["url"].as_s.should eq("/hosts/1")
  end

  it "finds a VM by its address and its tailscale address" do
    vm = WebHttp.vm("web01")
    SearchSpec.give_ip(vm, "10.0.0.5")
    Hotdish.db.writer.exec("UPDATE vms SET tailscale_ip = '100.64.0.9' WHERE id = ?", vm.id)
    by_ip = SearchSpec.search("10.0.0.5")
    SearchSpec.titles(by_ip, "vms").should eq(["web01"])
    ips = SearchSpec.group(by_ip, "ips")
    ips.first["title"].as_s.should eq("10.0.0.5")
    ips.first["url"].as_s.should eq("/vms/web01")
    ips.first["detail"].as_s.should contain("web01")
    SearchSpec.titles(SearchSpec.search("100.64"), "vms").should eq(["web01"])
  end

  it "sends a free address to its host's IP tab" do
    reply = SearchSpec.search("10.0.0.7")
    ip = SearchSpec.group(reply, "ips").first
    ip["url"].as_s.should eq("/hosts/1?tab=ips")
    ip["detail"].as_s.should contain("Free")
  end

  it "finds hosts with their tabs and VMs" do
    WebHttp.vm("web01")
    reply = SearchSpec.search("loc")
    host = SearchSpec.group(reply, "hosts").first
    host["title"].as_s.should eq("local")
    host["actions"].as_a.map(&.["url"].as_s).should eq(["/hosts/1", "/hosts/1?tab=ips", "/hosts/1?tab=updates"])
    host["related"][0]["rows"][0]["title"].as_s.should eq("web01")
  end

  it "finds jobs by id, kind and label" do
    WebHttp.vm("web01")
    id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor, vm_name) VALUES (1, 'drill', 'admin', 'web01')").last_insert_id
    by_id = SearchSpec.group(SearchSpec.search(id.to_s), "jobs")
    by_id.first["url"].as_s.should eq("/jobs/#{id}")
    SearchSpec.titles(SearchSpec.search("drill"), "jobs").should eq(["Restore drill web01"])
    SearchSpec.titles(SearchSpec.search("restore dr"), "jobs").should eq(["Restore drill web01"])
  end

  it "finds SSH keys by name" do
    VMSpec.seed_key("laptop")
    SearchSpec.titles(SearchSpec.search("lapt"), "ssh_keys").should eq(["laptop"])
  end

  it "treats LIKE wildcards as plain text" do
    VMSpec.seed_key("work_1")
    VMSpec.seed_key("workx1")
    VMSpec.seed_key("100%key")
    SearchSpec.titles(SearchSpec.search("k_1"), "ssh_keys").should eq(["work_1"])
    SearchSpec.titles(SearchSpec.search("0%"), "ssh_keys").should eq(["100%key"])
    SearchSpec.search("%%").json["groups"].as_a.should be_empty
    SearchSpec.search("__").json["groups"].as_a.should be_empty
  end

  it "caps results per type and ranks exact and prefix matches first" do
    (1..9).each { |number| WebHttp.vm("app0#{number}") }
    WebHttp.vm("myapp")
    WebHttp.vm("app")
    titles = SearchSpec.titles(SearchSpec.search("app"), "vms")
    titles.size.should eq(Hotdish::Web::Routes::Search::LIMIT)
    titles.first.should eq("app")
    titles.should_not contain("myapp")
  end

  it "returns nothing for a one letter search" do
    WebHttp.vm("web01")
    reply = SearchSpec.search("w")
    reply.status.should eq(200)
    reply.json["groups"].as_a.should be_empty
  end

  it "only looks up jobs for a one digit search" do
    vm = WebHttp.vm("web01")
    SearchSpec.give_ip(vm, "10.0.0.5")
    id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor, vm_name) VALUES (1, 'backup', 'admin', 'web01')").last_insert_id
    reply = SearchSpec.search(id.to_s)
    reply.json["groups"].as_a.map(&.["key"].as_s).should eq(["jobs"])
  end

  it "labels the gateway and matches key fingerprints from the start" do
    SearchSpec.group(SearchSpec.search("10.0.0.1"), "ips").first["detail"].as_s.should contain("Gateway")
    VMSpec.seed_key("laptop")
    SearchSpec.titles(SearchSpec.search("SHA256:lap"), "ssh_keys").should eq(["laptop"])
    SearchSpec.titles(SearchSpec.search("apto"), "ssh_keys").should eq(["laptop"])
  end

  it "does not write to the database" do
    vm = WebHttp.vm("web01")
    SearchSpec.give_ip(vm, "10.0.0.5")
    browser = WebBrowser.session
    before = WebHttp.table_counts
    ["web", "10.0", "local", "1", "backup", "laptop"].each do |term|
      SearchSpec.search(term, browser).status.should eq(200)
    end
    WebHttp.table_counts.should eq(before)
  end

  it "puts the search button and the palette on every page" do
    body = WebBrowser.session.get("/vms").body
    body.should contain("data-palette-open")
    body.should contain(%(data-palette-url="/api/v1/search"))
    body.should contain("/assets/js/palette.js")
  end
end
