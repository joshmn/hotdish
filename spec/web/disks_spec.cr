require "./support/http"
require "../../src/hotdish/web/routes/disks"

Hotdish::Web::Routes::Disks.draw

class WebDiskHost < VMSpec::StubHost
  def add_data_disk(name : String, disk : DataDisk) : DiskAttach
    DiskAttach.new("vdb", true)
  end

  def grow_data_disk(name : String, disk : DataDisk) : Bool
    true
  end

  def remove_data_disk(name : String, disk : DataDisk) : Nil
  end
end

private def disk_setup : WebDiskHost
  host = VMSpec.setup(WebDiskHost.new)
  VMSpec.seed_pool
  WebHttp.vm("web01")
  host.add_domain("web01", Hotdish::HostTypes::DomainState::Running)
  host
end

describe "extra disks on the web" do
  it "adds a disk from the settings tab and shows it with its size everywhere" do
    disk_setup
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/disks", {"name" => "data", "size" => "50G"})
    reply.status.should eq(302)
    reply.location.to_s.should eq("/vms/web01?tab=settings#disks")
    settings = browser.get("/vms/web01?tab=settings").body
    settings.should contain("Extra disks")
    settings.should contain("/dev/disk/by-id/virtio-data")
    settings.should contain("id=\"modal_disk_remove_data\"")
    settings.should contain("add this line to /etc/fstab: LABEL=data /mnt/data ext4 defaults,nofail 0 2")
    browser.get("/vms/web01").body.should contain("90 GB total (40 GB system disk, 50 GB on 1 extra disk)")
    browser.get("/vms").body.should contain("90 GB</td>")
    api = WebBrowser.token.get("/api/v1/vms/web01").json["vm"]
    api["disk_total_gb"].as_i64.should eq(90)
    api["data_disks"].as_a.first["name"].as_s.should eq("data")
  end

  it "manages disks over the api and asks for the typed name to remove one" do
    disk_setup
    api = WebBrowser.token
    created = api.post_json("/api/v1/vms/web01/disks", %({"name": "data", "size_gb": 20}))
    created.status.should eq(201)
    created.json["disk"]["by_id"].as_s.should eq("/dev/disk/by-id/virtio-data")
    created.json["message"].as_s.should contain("Added data (20 GB)")
    api.get("/api/v1/vms/web01/disks").json["disks"].as_a.size.should eq(1)
    api.post_json("/api/v1/vms/web01/disks/data/grow", %({"size_gb": 30})).json["disk"]["size_gb"].as_i64.should eq(30)
    bad = api.post_json("/api/v1/vms/web01/disks", %({"name": "Data-1", "size_gb": 20}))
    bad.status.should eq(422)
    refused = api.post_json("/api/v1/vms/web01/disks/data/remove", %({"confirm_name": "nope"}))
    refused.status.should eq(422)
    refused.json["error"].as_s.should eq("type data to confirm removing the disk")
    api.post_json("/api/v1/vms/web01/disks/data/remove", %({"confirm_name": "data"})).status.should eq(200)
    api.get("/api/v1/vms/web01/disks").json["disks"].as_a.should be_empty
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.disk_remove' AND result = 'ok'").as(Int64).should eq(1)
  end

  it "says what the reinstall does to extra disks" do
    disk_setup
    WebBrowser.session.get("/vms/web01?tab=settings&section=manage").body.should contain("and so do extra disks unless you choose to delete them.")
  end
end
