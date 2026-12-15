require "./support/http"
require "../../src/hotdish/web/controllers/isos_controller"
require "../../src/hotdish/web/controllers/images_controller"

class WebImagesHost < VMSpec::StubHost
  property image_files = [] of Hotdish::HostTypes::ImageFile
  getter deleted_images = [] of String

  def list_images : Array(Hotdish::HostTypes::ImageFile)
    raise Hotdish::Host::Error.new(images_refusal) unless supports?("images")
    @image_files
  end

  def fetch_image(image : Hotdish::HostTypes::ImageSpec, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::ImageFile
    file = Hotdish::HostTypes::ImageFile.new(File.basename(image.path), 1000_i64, 1_i64, "ab" * 32)
    @image_files << file
    file
  end

  def delete_image(file : String) : Nil
    @deleted_images << file
    @image_files.reject! { |entry| entry.file == file }
  end
end

private def images_host : WebImagesHost
  host = VMSpec.setup(WebImagesHost.new)
  host.features = Set{"os_profiles", "isos", "images"}
  VMSpec.seed_pool
  host
end

private def golden_body : String
  {name: "Golden web", url: "https://images.example.com/golden.qcow2", checksum: "a" * 64, arch: "amd64", behaves_like: "debian"}.to_json
end

describe "Images over HTTP" do
  it "does not dispatch image mutation actions for OPTIONS requests from a read-only token" do
    images_host
    browser = WebBrowser.token("read")
    choice = Hotdish::VMs::Systems.all.find!(&.enabled?)
    reply = browser.send("OPTIONS", "/system/images/systems/#{choice.id}/disable", nil, {} of String => String)
    reply.status.should eq(405)
    Hotdish::VMs::Systems.all.find! { |system| system.id == choice.id }.enabled?.should be_true
  end

  it "renders the page with systems, the server's images and the custom form" do
    host = images_host
    host.image_files = [Hotdish::HostTypes::ImageFile.new("noble-server-cloudimg-amd64.img", 600_000_000_i64, 10_i64, "ab" * 32, nil, nil, "Tue, 02 Dec 2026 10:00:00 GMT", 20_i64)]
    browser = WebBrowser.session
    browser.post_json("/api/v1/images/custom", golden_body).status.should eq(201)
    reply = browser.get("/system/images")
    reply.status.should eq(200)
    reply.body.should contain("Systems offered")
    reply.body.should contain("Images on each host")
    reply.body.should contain("Your own images")
    reply.body.should contain("Published Dec 2, 2026")
    reply.body.should contain("action=\"/system/images/systems/debian-12/disable\"")
    reply.body.should contain("Golden web")
    reply.body.should contain("cloud-init")
    reply.body.should contain("js/images.js")
    reply.body.should contain(%(aria-label="Library sections"))
    reply.body.should contain(%(data-bs-target="#add_image"))
    reply.body.should contain("href=\"/system/images\"")
    copy_id = reply.body.match!(/<span id="(image_sha_1_\d+)">#{"ab" * 32}<\/span>/)[1]
    reply.body.should contain(%(data-copy="##{copy_id}"))
    golden = Hotdish::VMs::CustomImages.all.find! { |image| image.label == "Golden web" }
    reply.body.should contain(%(<span id="custom_image_sha_#{golden.id}">#{"a" * 64}</span>))
    reply.body.should contain(%(data-copy="#custom_image_sha_#{golden.id}"))
    reply.body.each_char.all?(&.ascii?).should be_true
  end

  it "turns systems off and on from the page and refuses the default" do
    images_host
    browser = WebBrowser.session
    reply = browser.post("/system/images/systems/debian-12/disable")
    reply.status.should eq(302)
    Hotdish::VMs::Systems.find!("debian-12").enabled?.should be_false
    browser.post("/system/images/systems/ubuntu-24.04/disable").status.should eq(302)
    Hotdish::VMs::Systems.find!("ubuntu-24.04").enabled?.should be_true
    browser.post("/system/images/systems/debian-13/default").status.should eq(302)
    Hotdish::Settings.string("vm.image").should eq("debian-13")
    browser.post("/system/images/systems/debian-12/enable").status.should eq(302)
    Hotdish::VMs::Systems.find!("debian-12").enabled?.should be_true
  end

  it "hides a turned-off system from the API list and refuses it by id" do
    images_host
    browser = WebBrowser.token
    browser.post_json("/api/v1/os/rocky-9/disable", "{}").json["system"]["enabled"].as_bool.should be_false
    browser.get("/api/v1/os").json["os"].as_a.map(&.["id"].as_s).should_not contain("rocky-9")
    library = browser.get("/api/v1/images").json
    library["systems"].as_a.find! { |entry| entry["id"] == "rocky-9" }["enabled"].as_bool.should be_false
    library["default"].as_s.should eq("ubuntu-24.04")
    refused = browser.post_json("/api/v1/vms", {name: "web09", os: "rocky-9", protected: false}.to_json)
    refused.status.should eq(422)
    refused.json["error"].as_s.should eq("Rocky Linux 9 is turned off. Turn it on under Images or pick a different system")
    browser.post_json("/api/v1/os/ubuntu-24.04/disable", "{}").status.should eq(422)
    browser.post_json("/api/v1/os/windows-95/enable", "{}").status.should eq(404)
  end

  it "adds, edits and deletes a custom image through the API and offers it on New VM" do
    images_host
    browser = WebBrowser.token
    added = browser.post_json("/api/v1/images/custom", golden_body)
    added.status.should eq(201)
    added.json["image"]["id"].as_s.should eq("custom-golden-web")
    added.json["image"]["username"].as_s.should eq("debian")
    entry = browser.get("/api/v1/os").json["os"].as_a.find! { |item| item["id"] == "custom-golden-web" }
    entry["custom"].as_bool.should be_true
    entry["family_label"].as_s.should eq("Your images")
    Hotdish::Web::Presenters::VMPresenter.os_choices.map(&.id).should contain("custom-golden-web")
    edited = browser.post_json("/api/v1/images/custom/custom-golden-web", {url: "https://images.example.com/golden-v2.qcow2"}.to_json)
    edited.status.should eq(200)
    edited.json["image"]["url"].as_s.should end_with("golden-v2.qcow2")
    browser.post_json("/api/v1/images/custom", {name: "No sum", url: "https://images.example.com/x.img", arch: "amd64", behaves_like: "ubuntu"}.to_json).status.should eq(422)
    browser.post_json("/api/v1/images/custom/custom-golden-web/delete", "{}").status.should eq(200)
    browser.get("/api/v1/os").json["os"].as_a.map(&.["id"].as_s).should_not contain("custom-golden-web")
  end

  it "keeps a VM's own turned-off system on its reinstall form only" do
    images_host
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'fedora-45') WHERE id = ?", vm.id)
    Hotdish::VMs::Systems.set_enabled("fedora-45", false, VMSpec.actor)
    Hotdish::Web::Presenters::VMPresenter.os_choices.map(&.id).should_not contain("fedora-45")
    image = Hotdish::VMs::Images.find_by_name?("fedora-45")
    Hotdish::Web::Presenters::VMPresenter.os_choices(image).map(&.id).should contain("fedora-45")
  end

  it "lists, downloads and deletes a server's images through the API" do
    host = images_host
    host.image_files = [Hotdish::HostTypes::ImageFile.new("old.img", 5_i64, 1_i64)]
    browser = WebBrowser.token
    listing = browser.get("/api/v1/hosts/1/images").json
    listing["error"].raw.should be_nil
    rows = listing["images"].as_a
    rows.find! { |row| row["os_id"] == "debian-12" }["state"].as_s.should eq("missing")
    rows.find! { |row| row["file"] == "old.img" }["state"].as_s.should eq("unused")
    reply = browser.post_json("/api/v1/hosts/local/images/download", {os: "debian-12"}.to_json)
    reply.status.should eq(202)
    VMSpec.wait_idle
    job = Hotdish::Jobs.find(reply.json["job_id"].as_i64).not_nil!
    job.status.should eq("succeeded")
    Hotdish::Web::Presenters::JobSubjects.path(job.subject).should eq("/system/images")
    browser.get("/api/v1/hosts/1/images").json["images"].as_a.find! { |row| row["os_id"] == "debian-12" }["state"].as_s.should eq("downloaded")
    browser.post_json("/api/v1/hosts/1/images/delete", {file: "old.img"}.to_json).status.should eq(200)
    host.deleted_images.should eq(["old.img"])
  end

  it "refuses to delete an image a VM needs and says which" do
    images_host
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'debian-12') WHERE id = ?", vm.id)
    browser = WebBrowser.token
    reply = browser.post_json("/api/v1/hosts/1/images/delete", {file: "debian-12-genericcloud-amd64.qcow2"}.to_json)
    reply.status.should eq(409)
    reply.json["error"].as_s.should contain("web01 was made from it and needs it to reinstall")
  end

  it "says plainly when a server's agent is too old" do
    host = images_host
    host.features = Set{"os_profiles", "isos"}
    browser = WebBrowser.token
    browser.get("/api/v1/hosts/1/images").json["error"].as_s.should contain("agent is too old")
    reply = browser.post_json("/api/v1/hosts/1/images/download", {os: "debian-12"}.to_json)
    reply.status.should eq(409)
    reply.json["error"].as_s.should contain("update local first, its agent is too old")
  end

  it "labels a VM on a custom image with the image's own label in the API" do
    images_host
    browser = WebBrowser.token
    browser.post_json("/api/v1/images/custom", golden_body).status.should eq(201)
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'custom-golden-web') WHERE id = ?", vm.id)
    browser.get("/api/v1/vms/web01").json["vm"]["os_label"].as_s.should eq("Golden web")
    browser.get("/api/v1/vms").json["vms"].as_a.find! { |row| row["name"] == "web01" }["os_label"].as_s.should eq("Golden web")
  end

  it "keeps padded values out of a custom image edited from the page" do
    images_host
    browser = WebBrowser.token
    browser.post_json("/api/v1/images/custom", golden_body).status.should eq(201)
    session = WebBrowser.session
    reply = session.post("/system/images/custom/custom-golden-web", {"name" => "  Golden v2 ", "url" => " https://images.example.com/golden-v2.qcow2 ", "checksum" => " #{"b" * 64} "})
    reply.status.should eq(302)
    image = Hotdish::VMs::Images.all.find!(&.name.== "custom-golden-web")
    image.label.should eq("Golden v2")
    image.source_url.should eq("https://images.example.com/golden-v2.qcow2")
    image.checksum.should eq("sha256:" + "b" * 64)
  end
end
