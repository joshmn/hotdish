require "./support/http"
require "../../src/hotdish/web/controllers/isos_controller"

private def upload_through_api(browser : WebBrowser, data : String, name : String = "custom.iso") : JSON::Any
  begun = browser.post_json("/api/v1/hosts/local/isos/uploads", {name: name, size_bytes: data.bytesize}.to_json)
  begun.status.should eq(201)
  iso_id = begun.json["iso"]["id"].as_i64
  first = browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=0", data[0, 5], {"Content-Type" => "application/octet-stream"})
  first.status.should eq(200)
  first.json["offset"].as_i64.should eq(5)
  wrong = browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=2", data[2, 3], {"Content-Type" => "application/octet-stream"})
  wrong.status.should eq(422)
  wrong.json["error"].as_s.should contain("start there")
  rest = browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=5", data[5..], {"Content-Type" => "application/octet-stream"})
  rest.json["offset"].as_i64.should eq(data.bytesize)
  done = browser.post_json("/api/v1/isos/#{iso_id}/upload/finish", {sha256: Digest::SHA256.hexdigest(data)}.to_json)
  done.status.should eq(200)
  done.json["iso"]
end

describe "ISOs over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "uploads an ISO in chunks with a token and lists it" do
    browser = WebBrowser.token
    iso = upload_through_api(browser, "0123456789abcdef")
    iso["status"].as_s.should eq("ready")
    iso["size_bytes"].as_i64.should eq(16)
    listing = browser.get("/api/v1/hosts/1/isos").json
    listing["folder"].as_s.should eq("/var/lib/hotdish/isos")
    listing["isos"].as_a.map(&.["name"].as_s).should eq(["custom.iso"])
    browser.get("/api/v1/isos").json["isos"].as_a.size.should eq(1)
  end

  it "preserves binary upload bytes through the authenticated Amber request chain" do
    browser = WebBrowser.session
    data = String.new(Bytes[0, 255, 128, 0, 13, 10, 65])
    begun = browser.post_json("/api/v1/hosts/1/isos/uploads", {name: "binary.iso", size_bytes: data.bytesize}.to_json)
    begun.status.should eq(201)
    iso_id = begun.json["iso"]["id"].as_i64
    headers = {"Content-Type" => "application/octet-stream", "X-CSRF-Token" => browser.csrf.not_nil!}
    uploaded = browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=0", data, headers)
    uploaded.status.should eq(200)
    uploaded.json["offset"].as_i64.should eq(data.bytesize)
    finished = browser.post_json("/api/v1/isos/#{iso_id}/upload/finish", {sha256: Digest::SHA256.hexdigest(data)}.to_json)
    finished.status.should eq(200)
    finished.json["iso"]["sha256"].as_s.should eq(Digest::SHA256.hexdigest(data))
  end

  it "refuses an upload chunk without the CSRF header from a browser session" do
    browser = WebBrowser.session
    begun = browser.post_json("/api/v1/hosts/1/isos/uploads", {name: "a.iso", size_bytes: 4}.to_json)
    begun.status.should eq(201)
    iso_id = begun.json["iso"]["id"].as_i64
    browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=0", "abcd", {"Content-Type" => "application/octet-stream"}).status.should eq(403)
    browser.send("PUT", "/api/v1/isos/#{iso_id}/upload?offset=0", "abcd", {"Content-Type" => "application/octet-stream", "X-CSRF-Token" => browser.csrf.not_nil!}).status.should eq(200)
  end

  it "starts a download job from the API and refuses plain http" do
    browser = WebBrowser.token
    reply = browser.post_json("/api/v1/hosts/1/isos", {url: "https://example.com/netinst.iso", checksum: "a" * 64}.to_json)
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    reply.json["iso"]["status"].as_s.should eq("downloading")
    VMSpec.wait_idle
    subject = Hotdish::Jobs.find(reply.json["job_id"].as_i64).not_nil!.subject
    subject.type.should eq("iso")
    Hotdish::Web::Presenters::JobSubjects.path(subject).should eq("/hosts/1/isos")
    Hotdish::Web::Presenters::JobSubjects.type_label("iso").should eq("ISO")
    browser.post_json("/api/v1/hosts/1/isos", {url: "http://example.com/netinst.iso"}.to_json).status.should eq(422)
  end

  it "keeps padded values out of an ISO added by link from the page" do
    reply = WebBrowser.session.post("/hosts/1/isos", {"url" => "  https://example.com/netinst.iso ", "name" => " padded.iso ", "checksum" => " #{"a" * 64} "})
    reply.status.should eq(302)
    VMSpec.wait_idle
    iso = Hotdish::Isos::Repo.find_by_name?(1_i64, "padded.iso").not_nil!
    iso.name.should eq("padded.iso")
  end

  it "creates a VM from an ISO, ejects it and won't delete the ISO in between" do
    browser = WebBrowser.token
    iso = upload_through_api(browser, "installer!")
    reply = browser.post_json("/api/v1/vms/iso", {name: "inst01", iso: "custom.iso", system: "linux", ram: "1G", disk: "10G", protected: false}.to_json)
    reply.status.should eq(201)
    reply.json["vm"]["os"].as_s.should eq("iso")
    VMSpec.wait_idle
    vm = browser.get("/api/v1/vms/inst01").json["vm"]
    vm["iso_install"]["iso"].as_s.should eq("custom.iso")
    vm["iso_install"]["guest_agent"].as_bool.should be_false
    blocked = browser.post_json("/api/v1/isos/#{iso["id"]}/delete", "{}")
    blocked.status.should eq(409)
    blocked.json["error"].as_s.should contain("inst01 has custom.iso")
    eject = browser.post_json("/api/v1/vms/inst01/eject-iso", "{}")
    eject.status.should eq(200)
    eject.json["ejected"].as_a.size.should eq(1)
    browser.post_json("/api/v1/isos/#{iso["id"]}/delete", "{}").status.should eq(200)
  end

  it "shows the new VM from ISO form with the server's ISOs, and the install notes on the VM page" do
    host = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    host.iso_files["debian.iso"] = 100_i64
    Hotdish::Isos.listing(host)
    browser = WebBrowser.session
    html = browser.get("/vms/new/iso").body
    html.should contain(%(action="/vms/iso"))
    html.should contain(%(<option value="1">debian.iso</option>))
    html.should contain(%(name="system"))
    html.should contain("Windows 11")
    html.should contain("Until the QEMU guest agent is installed")
    iso = Hotdish::Isos::Repo.find_by_name?(1_i64, "debian.iso").not_nil!
    created = browser.post("/vms/iso", {"name" => "inst02", "host_id" => "1", "iso_id" => iso.id.to_s, "system" => "linux", "firmware" => "auto", "tpm" => "auto", "vcpus" => "1", "ram" => "1G", "disk" => "10G", "address_mode" => "auto", "protected" => "false"})
    created.status.should eq(302)
    created.location.should eq("/vms/inst02")
    VMSpec.wait_idle
    page = browser.get("/vms/inst02").body
    page.should contain("Installed from an ISO")
    page.should contain(%(data-copy="#iso_net_address"))
    page.should contain("255.255.255.240")
    page.should_not contain("(/28)")
    page.should_not contain(%(data-copy="#iso_net6_address"))
    page.should contain(%(action="/vms/inst02/eject-iso"))
    page.should contain("run commands or saved scripts inside it")
    Hotdish::VMs::IsoAgent.answered(1_i64, "inst02")
    browser.get("/vms/inst02").body.should contain("The QEMU guest agent answered on")
  end

  it "lists the IPv6 settings to type into the installer when the VM has an IPv6 address" do
    host = Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost)
    host.features << "iso_ipv6"
    VMSpec.seed_ipv6
    host.iso_files["debian.iso"] = 100_i64
    Hotdish::Isos.listing(host)
    iso = Hotdish::Isos::Repo.find_by_name?(1_i64, "debian.iso").not_nil!
    Hotdish::VMs::IsoInstalls.create(Hotdish::VMs::IsoInstalls::Params.new(name: "inst03", iso_id: iso.id, vcpus: 1, ram_mb: 1024_i64, disk_gb: 10_i64, protected: false), VMSpec.actor)
    VMSpec.wait_idle
    v6 = Hotdish::VMs::IpPool.ipv6_for(Hotdish::VMs::Repo.find_by_name!("inst03").id).not_nil!
    page = WebBrowser.session.get("/vms/inst03").body
    page.should contain(%(id="iso_net6_address" type="text" value="#{v6.address}"))
    page.should contain(%(id="iso_net6_prefix" type="text" value="64"))
    page.should contain(%(id="iso_net6_gateway" type="text" value="fe80::1"))
    page.should contain(%(id="iso_net6_dns" type="text" value="2606:4700:4700::1111"))
    page.should contain(%(id="iso_net_address" type="text" value="10.0.0.))
  end
end
