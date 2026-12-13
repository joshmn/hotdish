require "./support/http"

private GIB = 1024_i64 * 1024 * 1024

private def outside(host : VMSpec::StubHost, name : String, mac : String, address : String, disks : Array(Hotdish::HostTypes::ImportDisk)) : Nil
  host.add_domain(name, uuid: "uuid-#{name}", macs: [mac])
  nics = [Hotdish::HostTypes::ImportNic.new(mac, "br0", nil)]
  interfaces = [Hotdish::HostTypes::GuestInterface.new("eth0", mac, ["#{address}/24"])]
  host.import_looks[name] = Hotdish::HostTypes::ImportLook.new(host.domain(name).not_nil!, disks, nics, true, "ubuntu", "24.04", "Ubuntu 24.04", ["deploy"], interfaces, "203.0.113.1")
  host.interfaces[name] = interfaces
end

private def setup_outside : VMSpec::StubHost
  host = VMSpec.setup
  outside(host, "web-01", "52:54:00:aa:00:01", "203.0.113.24", [Hotdish::HostTypes::ImportDisk.new("vda", "/var/lib/libvirt/images/web-01.qcow2", false, 500_i64 * GIB, nil, true)])
  outside(host, "db-01", "52:54:00:aa:00:02", "203.0.113.25", [
    Hotdish::HostTypes::ImportDisk.new("vda", "/var/lib/libvirt/images/db-01.qcow2", false, 40_i64 * GIB, nil, true),
    Hotdish::HostTypes::ImportDisk.new("vdb", "/dev/vg0/db-01", true, 200_i64 * GIB, "data", false, "it's on a block device"),
  ])
  host
end

describe "bringing in VMs" do
  it "says which disks stay in place and why the others get copied" do
    setup_outside
    reply = WebBrowser.session.get("/hosts/1/bring-in")
    reply.status.should eq(200)
    reply.body.should contain("In place")
    reply.body.should contain("Copies vdb, 200")
    reply.body.should contain("on a block device")
    reply.body.should_not contain("Copies vda")
  end

  it "brings a VM in and offers its network settings as a separate step" do
    host = setup_outside
    browser = WebBrowser.session
    browser.post("/hosts/1/bring-in", {"vms[]" => "web-01", "user_web-01" => "deploy", "restart" => "later"}).status.should eq(302)
    VMSpec.wait_idle
    host.imported.map(&.name).should eq(["web-01"])
    host.filters.should be_empty
    browser.get("/vms/web-01/network").body.should contain("Take over")
    browser.post("/vms/web-01/network/take", {"tab" => "network"}).location.not_nil!.should start_with("/jobs/")
    VMSpec.wait_idle
    browser.get("/vms/web-01/network").body.should_not contain("Take over")
    host.filters.size.should eq(1)
  end

  it "shows why the request failed even when the host can't be read either" do
    setup_outside
    Hotdish::Hosts.clear
    reply = WebBrowser.session.post("/hosts/1/bring-in", {"vms[]" => "web-01", "restart" => "schedule"})
    reply.body.should contain("Pick a time for the restart")
    reply.body.should contain("connected")
  end
end
