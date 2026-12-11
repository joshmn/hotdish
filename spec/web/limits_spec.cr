require "./support/http"

class WebLimitsHost < VMSpec::StubHost
  getter limit_calls = [] of Hotdish::HostTypes::VmLimits

  def sets_vm_limits? : Bool
    true
  end

  def set_vm_limits(name : String, mac : String, limits : Hotdish::HostTypes::VmLimits) : Nil
    limit_calls << limits
  end
end

private def limits_setup : WebLimitsHost
  host = WebLimitsHost.new
  VMSpec.setup(host)
  VMSpec.seed_pool
  host
end

private def page_for(vm : Hotdish::VMs::VM, tab : String) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, tab)
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page.section = "resources"
  page
end

describe "vm speed limits on the web" do
  it "sums up the current limits on the settings tab, not the overview" do
    limits_setup
    vm = WebHttp.vm("web01")
    WebSpec.render_vm_show(page_for(vm, "settings")).should contain("No speed limits.")
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50, net_out_mbit: 100))
    WebSpec.render_vm_show(page_for(vm, "settings")).should contain("Disk reads up to 50 MB/s, uploads up to 100 Mbit/s.")
    WebSpec.render_vm_show(page_for(vm, "overview")).should_not contain("Disk reads up to")
  end

  it "has a form with plain labels and units on the settings tab" do
    limits_setup
    vm = WebHttp.vm("web01")
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_write_iops: 500))
    html = WebSpec.render_vm_show(page_for(vm, "settings"))
    html.should contain(%(action="/vms/web01/limits"))
    html.should contain("Download speed")
    html.should contain("operations per second")
    html.should contain("Mbit/s")
    html.should contain(%(name="disk_write_iops" type="number" min="0" max="1000000" step="1" value="500"))
  end

  it "saves the form, treating blank boxes as no limit" do
    host = limits_setup
    vm = WebHttp.vm("web01")
    reply = WebBrowser.session.post("/vms/web01/limits", {
      "tab" => "settings", "disk_read_mbps" => "80", "disk_write_mbps" => "", "disk_read_iops" => "0", "disk_write_iops" => "0",
      "net_in_mbit" => "200", "net_in_burst_mb" => "20", "net_out_mbit" => "0", "net_out_burst_mb" => "0",
    })
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01/settings/resources#speed-limits")
    host.limit_calls.last.should eq(Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 80, net_in_mbit: 200, net_in_burst_mb: 20))
    Hotdish::VMs::Limits.for(vm.id).net_in_mbit.should eq(200)
  end

  it "changes only the fields an API call sends" do
    host = limits_setup
    vm = WebHttp.vm("web01")
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50))
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/limits", %({"net_out_mbit": 30}))
    reply.status.should eq(200)
    reply.json["limits"]["disk_read_mbps"].as_i.should eq(50)
    reply.json["limits"]["net_out_mbit"].as_i.should eq(30)
    host.limit_calls.last.net_out_mbit.should eq(30)
    WebBrowser.token.get("/api/v1/vms/web01").json["vm"]["limits"]["net_out_mbit"].as_i.should eq(30)
    WebBrowser.token.post_json("/api/v1/vms/web01/limits", %({"none": true})).json["limits"]["disk_read_mbps"].as_i.should eq(0)
  end

  it "answers 422 for a burst without a speed" do
    limits_setup
    WebHttp.vm("web01")
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/limits", %({"net_in_burst_mb": 5}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should contain("download speed before setting a download burst")
  end
end
