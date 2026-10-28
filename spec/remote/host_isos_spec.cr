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

  it "shows the whole sha256 with a Copy button" do
    browser = HostIntakeBrowser.session
    Hotdish::Hosts.register(SpecSupport::TestHost.new(1_i64, "local"))
    browser.get("/hosts/1?tab=isos")
    sha = "cd" * 32
    Hotdish.db.writer.exec("UPDATE isos SET sha256 = ? WHERE name = 'debian.iso'", sha)
    iso_id = Hotdish.db.reader.scalar("SELECT id FROM isos WHERE name = 'debian.iso'").as(Int64)
    page = browser.get("/hosts/1?tab=isos").body
    page.should contain(%(<span id="iso_sha_#{iso_id}">#{sha}</span>))
    page.should contain(%(data-copy="#iso_sha_#{iso_id}"))
    page.should_not contain("text-truncate")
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
