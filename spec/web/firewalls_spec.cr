require "./support/http"

private def starter(name : String) : Hotdish::Firewalls::Firewall
  Hotdish::Firewalls::Repo.find_by_name?(name).not_nil!
end

describe "firewalls over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "lists the starter firewalls with what they allow" do
    html = WebBrowser.session.get("/network/firewalls").body
    html.should contain("Web")
    html.should contain("TCP 80 from anywhere, TCP 443 from anywhere")
    html.should contain("SSH from anywhere")
    html.should contain("Any from your tailnet")
    html.should contain(%(href="/network/firewalls/new"))
  end

  it "links the vms using a firewall to their network tab and shows the network tabs" do
    vm = WebHttp.vm("web01")
    web = starter("Web")
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.assign(conn, vm.id, [web.id]) }
    browser = WebBrowser.session
    html = browser.get("/network/firewalls").body
    html.should contain(%(href="/vms/web01/network"))
    html.should_not contain("tab=settings")
    html.should contain(%(aria-label="Network sections"))
    edit = browser.get("/network/firewalls/#{web.id}").body
    edit.should contain(%(href="/vms/web01/network"))
    edit.should contain(%(aria-label="breadcrumb"))
  end

  it "renders the new firewall form with a row template" do
    html = WebBrowser.session.get("/network/firewalls/new").body
    html.should contain(%(name="rule_protocol_0"))
    html.should contain(%(name="rule_protocol___INDEX__"))
    html.should contain("js/firewalls.js")
  end

  it "creates a firewall from the form rows" do
    reply = WebBrowser.session.post("/network/firewalls", {
      "name" => "Postgres",
      "rule_protocol_0" => "tcp", "rule_ports_0" => "5432", "rule_source_0" => "custom", "rule_cidr_0" => "10.0.0.0/24", "rule_note_0" => "app servers",
      "rule_protocol_3" => "icmp", "rule_ports_3" => "", "rule_source_3" => "tailnet", "rule_cidr_3" => "", "rule_note_3" => "",
    })
    reply.status.should eq(302)
    firewall = Hotdish::Firewalls::Repo.find_by_name?("Postgres").not_nil!
    Hotdish::Firewalls::Repo.rules(firewall.id).map(&.summary).should eq(["TCP 5432 from 10.0.0.0/24", "ICMP from your tailnet"])
    Hotdish::Firewalls::Repo.rules(firewall.id).first.note.should eq("app servers")
  end

  it "shows the error and keeps the rows when a rule is wrong" do
    reply = WebBrowser.session.post("/network/firewalls", {
      "name" => "Broken", "rule_protocol_0" => "tcp", "rule_ports_0" => "nope", "rule_source_0" => "any", "rule_cidr_0" => "", "rule_note_0" => "",
    })
    reply.status.should eq(422)
    reply.body.should contain("Rule 1: nope isn&#39;t a port")
    reply.body.should contain(%(value="nope"))
    Hotdish::Firewalls::Repo.find_by_name?("Broken").should be_nil
  end

  it "saves an edit and re-applies it to the vms using it" do
    vm = WebHttp.vm("web01")
    web = starter("Web")
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.assign(conn, vm.id, [web.id]) }
    reply = WebBrowser.session.post("/network/firewalls/#{web.id}", {
      "name" => "Web", "rule_protocol_0" => "tcp", "rule_ports_0" => "443", "rule_source_0" => "any", "rule_cidr_0" => "", "rule_note_0" => "",
    })
    reply.status.should eq(302)
    VMSpec.wait_idle
    Hotdish::Firewalls::Repo.rules(web.id).map(&.summary).should eq(["TCP 443 from anywhere"])
    Hotdish::Jobs.recent(10).map(&.kind).should contain("firewall.apply")
  end

  it "won't delete a firewall without the typed name or while in use" do
    vm = WebHttp.vm("web01")
    web = starter("Web")
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.assign(conn, vm.id, [web.id]) }
    browser = WebBrowser.session
    browser.post("/network/firewalls/#{web.id}/delete", {"confirm_name" => "Web"}).status.should eq(302)
    Hotdish::Firewalls::Repo.find?(web.id).should_not be_nil
    ssh = starter("SSH from anywhere")
    browser.post("/network/firewalls/#{ssh.id}/delete", {"confirm_name" => "nope"})
    Hotdish::Firewalls::Repo.find?(ssh.id).should_not be_nil
    browser.post("/network/firewalls/#{ssh.id}/delete", {"confirm_name" => "SSH from anywhere"})
    Hotdish::Firewalls::Repo.find?(ssh.id).should be_nil
  end

  it "has a JSON API" do
    browser = WebBrowser.token
    created = browser.post_json("/api/v1/firewalls", %({"name": "Mail", "rules": [{"protocol": "tcp", "ports": 25}, {"protocol": "tcp", "ports": "587", "source": "203.0.113.0/24"}]}))
    created.status.should eq(201)
    id = created.json["firewall"]["id"].as_i64
    created.json["firewall"]["rules"][1]["source"].as_s.should eq("203.0.113.0/24")
    browser.get("/api/v1/firewalls").json["firewalls"].as_a.map { |item| item["name"].as_s }.should contain("Mail")
    browser.post_json("/api/v1/firewalls/#{id}", %({"name": "Mail servers"})).json["firewall"]["rules"].as_a.size.should eq(2)
    browser.post_json("/api/v1/firewalls", %({"name": "Bad", "rules": [{"protocol": "icmp", "ports": "1"}]})).status.should eq(422)
    browser.post_json("/api/v1/firewalls/#{id}/delete", "{}").status.should eq(200)
    browser.get("/api/v1/firewalls/#{id}").status.should eq(404)
  end

  it "validates nested JSON rules and accepts an explicitly empty rules value" do
    browser = WebBrowser.token
    invalid_list = browser.post_json("/api/v1/firewalls", %({"name": "Broken", "rules": {"protocol": "tcp"}}))
    invalid_list.status.should eq(422)
    invalid_list.json["error"].as_s.should eq("rules has to be a list")
    invalid_rule = browser.post_json("/api/v1/firewalls", %({"name": "Broken", "rules": [42]}))
    invalid_rule.status.should eq(422)
    invalid_rule.json["error"].as_s.should eq("each rule has to be an object")
    Hotdish::Firewalls::Repo.find_by_name?("Broken").should be_nil

    empty = browser.post_json("/api/v1/firewalls", %({"name": "Empty", "rules": null}))
    empty.status.should eq(201)
    empty.json["firewall"]["rules"].as_a.should be_empty
  end

  it "assigns firewalls to a vm from its settings tab and the API" do
    vm = WebHttp.vm("web01")
    web = starter("Web")
    ssh = starter("SSH from anywhere")
    browser = WebBrowser.session
    body = URI::Params.build do |params|
      params.add("firewall_ids[]", web.id.to_s)
      params.add("firewall_ids[]", ssh.id.to_s)
      params.add("tab", "settings")
      params.add("_csrf", browser.csrf.not_nil!)
    end
    reply = browser.send("POST", "/vms/web01/firewalls", body, {"Content-Type" => "application/x-www-form-urlencoded"})
    reply.status.should eq(302)
    VMSpec.wait_idle
    Hotdish::Firewalls::Repo.for_vm(vm.id).map(&.name).sort.should eq(["SSH from anywhere", "Web"])
    WebBrowser.token.post_json("/api/v1/vms/web01/firewalls", %({"firewalls": ["Tailscale only"]})).status.should eq(202)
    VMSpec.wait_idle
    Hotdish::Firewalls::Repo.for_vm(vm.id).map(&.name).should eq(["Tailscale only"])
    WebBrowser.token.get("/api/v1/vms/web01/firewalls").json["firewalls"][0]["name"].as_s.should eq("Tailscale only")
    WebBrowser.token.post_json("/api/v1/vms/web01/firewalls", %({"firewalls": ["Nope"]})).status.should eq(422)
  end

  it "shows the firewall section on the vm network tab" do
    vm = WebHttp.vm("web01")
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.assign(conn, vm.id, [starter("Web").id]) }
    html = WebBrowser.session.get("/vms/web01/network").body
    html.should contain(%(action="/vms/web01/firewalls"))
    html.should contain(%(name="firewall_ids[]" value="#{starter("Web").id}" checked))
    html.should contain("TCP 443 from anywhere")
  end

  it "offers firewalls on the new vm form" do
    html = WebBrowser.session.get("/vms/new").body
    html.should contain(%(name="firewall_ids[]" value="#{starter("Tailscale only").id}"))
  end
end
