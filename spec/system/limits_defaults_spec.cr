require "../auth/route_support"

describe "speed limits under Defaults" do
  it "has its own tab that new VMs take their limits from" do
    browser = signed_in_browser
    page = browser.get("/system/defaults/limits")
    page.status.should eq(200)
    page.body.should contain("Speed limits for new VMs")
    page.body.should contain("Download speed (Mbit/s)")
    page.body.should contain("0 means no limit.")
    browser.get("/system/defaults").body.should contain(%(href="/system/defaults/limits"))
    form = {"_csrf" => browser.csrf}
    Hotdish::VMs::Limits::FIELDS.each { |field| form[Hotdish::VMs::Limits.setting_key(field.key)] = "0" }
    form["vm.limit_net_out_mbit"] = "250"
    browser.post("/system/defaults/limits", form).status.should eq(302)
    Hotdish::VMs::Limits.defaults.net_out_mbit.should eq(250)
    Hotdish::VMs::Limits.defaults.disk_read_mbps.should eq(0)
  end

  it "refuses negative numbers" do
    browser = signed_in_browser
    form = {"_csrf" => browser.csrf}
    Hotdish::VMs::Limits::FIELDS.each { |field| form[Hotdish::VMs::Limits.setting_key(field.key)] = "0" }
    form["vm.limit_disk_read_mbps"] = "-5"
    browser.post("/system/defaults/limits", form).status.should eq(422)
    Hotdish::VMs::Limits.defaults.disk_read_mbps.should eq(0)
  end
end
