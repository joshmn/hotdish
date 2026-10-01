require "./support/host_browser"
require "../../src/hotdish/web/routes/isos"

Hotdish::Web::Routes::Isos.draw

describe "the ISOs tab on a host" do
  it "lists the server's ISOs with the forms to add more" do
    browser = HostIntakeBrowser.session
    Hotdish::Hosts.register(SpecSupport::TestHost.new(1_i64, "local"))
    page = browser.get("/hosts/1?tab=isos").body
    page.should contain(">ISOs</a>")
    page.should contain("debian.iso")
    page.should contain("Was already in the folder")
    page.should contain(%(action="/hosts/1/isos"))
    page.should contain(%(action="/hosts/1/isos/virtio"))
    page.should contain(%(data-iso-upload data-host-id="1"))
    page.should contain("/var/lib/hotdish/isos")
    page.should contain(%(src="/assets/js/isos.js"))
  end

  it "changes the ISO folder from the Settings tab and refuses system folders" do
    browser = HostIntakeBrowser.session
    host = SpecSupport::TestHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    browser.get("/hosts/1?tab=settings").body.should contain(%(action="/hosts/1/iso-folder"))
    reply = browser.post("/hosts/1/iso-folder", {"folder" => "/etc/isos"})
    reply.status.should eq(302)
    Hotdish::Isos.host_folder(1_i64).should be_nil
    rows = Hotdish.db.reader.query_all("SELECT action FROM audit_log WHERE action = 'host.iso_folder'", as: String)
    rows.should be_empty
  end
end
