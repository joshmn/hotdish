require "./support/http"
require "../../src/hotdish/web/controllers/firewalls_controller"
require "../../src/hotdish/web/controllers/hosts_controller"
require "../../src/hotdish/web/controllers/updates_controller"

private def flash_text(reply : WebBrowser::Reply) : String
  cookie = reply.headers.get?("Set-Cookie").try(&.find(&.starts_with?("hotdish_flash="))) || ""
  raw = cookie.lchop("hotdish_flash=").split(';').first
  Array({String, String}).from_json(URI.decode_www_form(raw)).last?.try(&.[1]) || ""
end

describe "typed confirmation names" do
  before_each do
    WebHttp.setup
  end

  it "ignores stray spaces when deleting a firewall" do
    firewall = Hotdish::Firewalls::Service.create("Scratch", [] of Hotdish::Firewalls::RuleInput, VMSpec.actor)
    reply = WebBrowser.session.post("/network/firewalls/#{firewall.id}/delete", {"confirm_name" => "  Scratch "})
    reply.status.should eq(302)
    Hotdish::Firewalls::Repo.find?(firewall.id).should be_nil
  end

  it "ignores stray spaces when removing a host" do
    id = Hotdish.db.writer.exec("INSERT INTO hosts (name, kind) VALUES ('rack', 'remote')").last_insert_id
    reply = WebBrowser.session.post("/hosts/#{id}/remove", {"confirm" => " rack "})
    reply.status.should eq(302)
    flash_text(reply).should start_with("Removed rack")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE id = ?", id, as: Int64).should eq(0)
  end

  it "ignores stray spaces when rebooting a host" do
    reply = WebBrowser.session.post("/system/updates/1/reboot", {"confirm" => " local "})
    reply.status.should eq(302)
    flash_text(reply).should_not contain("to confirm the reboot")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'host.reboot'", as: Int64).should eq(1)
  end
end
