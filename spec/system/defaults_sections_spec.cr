require "../auth/route_support"

describe "defaults page groups" do
  it "puts every card in exactly one group" do
    ids = Hotdish::Web::Forms::DefaultsForm.groups.map(&.id)
    grouped = Hotdish::Web::Forms::DefaultsForm::SECTIONS.flat_map { |section| section[2] }
    grouped.sort.should eq(ids.sort)
    grouped.uniq.size.should eq(grouped.size)
  end

  it "lists the cards under VMs, Servers and Panel" do
    browser = signed_in_browser
    page = browser.get("/system/defaults").body
    vms = page.index!(%(id="vms">VMs</h3>))
    servers = page.index!(%(id="servers">Hosts</h3>))
    panel = page.index!(%(id="panel">Panel</h3>))
    (vms < servers && servers < panel).should be_true
    page.index!(%(href="/system/defaults/backups")).should be < servers
    page.index!(%(href="/system/defaults/capacity")).should be < servers
    page.index!(%(href="/system/defaults/hardening")).should be > servers
    page.index!(%(href="/system/defaults/hardening")).should be < panel
    page.index!(%(href="/system/defaults/retention")).should be > panel
  end

  it "shows only the tabs of the card's own group" do
    browser = signed_in_browser
    page = browser.get("/system/defaults/hardening").body
    page.should contain(%(href="/system/defaults#servers">Hosts</a>))
    page.should contain(%(href="/system/defaults/checkins"))
    page.should contain(%(href="/system/defaults/servers"))
    page.should_not contain(%(href="/system/defaults/backups"))
    page.should_not contain(%(href="/system/defaults/retention"))
    page.should contain("under Security on its Maintenance tab")
    browser.get("/system/defaults/vm").body.should contain("that host&#39;s Settings tab")
  end
end
