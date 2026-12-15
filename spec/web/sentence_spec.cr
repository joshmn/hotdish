require "./support/http"
require "../../src/hotdish/web/controllers/firewalls_controller"
require "../../src/hotdish/web/controllers/private_networks_controller"

private def flash_text(reply : WebBrowser::Reply) : String
  cookie = reply.headers.get?("Set-Cookie").try(&.find(&.starts_with?("hotdish_flash="))) || ""
  raw = cookie.lchop("hotdish_flash=").split(';').first
  Array({String, String}).from_json(URI.decode_www_form(raw)).last?.try(&.[1]) || ""
end

describe "error sentences that start with a VM name" do
  before_each do
    WebHttp.setup
  end

  it "keeps the VM name as typed on a private network error" do
    WebHttp.vm("web01")
    Hotdish.db.writer.exec("INSERT INTO private_networks (host_id, name, cidr) VALUES (1, 'backend', '10.77.0.0/24')")
    network_id = Hotdish.db.reader.query_one("SELECT id FROM private_networks WHERE name = 'backend'", as: Int64)
    reply = WebBrowser.session.post("/network/private/#{network_id}/members/web01/remove")
    reply.status.should eq(302)
    flash_text(reply).should start_with("web01 isn't on backend")
  end

  it "keeps the VM name as typed when a firewall delete is refused" do
    vm = WebHttp.vm("web01")
    firewall = Hotdish::Firewalls::Service.create("web01", [] of Hotdish::Firewalls::RuleInput, VMSpec.actor)
    Hotdish.db.transaction { |conn| Hotdish::Firewalls::Repo.assign(conn, vm.id, [firewall.id]) }
    reply = WebBrowser.session.post("/network/firewalls/#{firewall.id}/delete", {"confirm_name" => "web01"})
    reply.status.should eq(302)
    flash_text(reply).should start_with("web01 is still assigned")
  end

  it "keeps the VM name as typed in backup and defaults sentences" do
    WebHttp.vm("web01")
    Hotdish::Web::Presenters::BackupsPresenter.sentence("web01 is busy", "It failed").should eq("web01 is busy.")
    Hotdish::Web::Presenters::BackupsPresenter.sentence("disk is full", "It failed").should eq("Disk is full.")
    Hotdish::Web::Presenters::BackupsPresenter.sentence("  ", "the backup didn't start").should eq("The backup didn't start.")
    Hotdish::Web::Forms::DefaultsForm.sentence("web01 is busy").should eq("web01 is busy.")
    Hotdish::Web::Forms::DefaultsForm.sentence(nil).should eq("That didn't work.")
  end
end
