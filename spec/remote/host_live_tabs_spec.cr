require "./support/host_browser"

class LiveTabHost < SpecSupport::TestHost
  property drives = [Hotdish::HostTypes::SmartReport.new("/dev/sda", true, "PASSED")]
  property pending = Hotdish::HostTypes::PendingUpdates.new(3, 1, true, ["openssl"])
  property failure : String? = nil
  property ssh_state : String = "off"
  property smart_reads : Int32 = 0
  property update_reads : Int32 = 0

  def smart : Array(Hotdish::HostTypes::SmartReport)
    @smart_reads += 1
    failure.try { |message| raise Hotdish::Host::Error.new(message) }
    drives
  end

  def pending_updates : Hotdish::HostTypes::PendingUpdates
    @update_reads += 1
    failure.try { |message| raise Hotdish::Host::Error.new(message) }
    pending
  end

  def tailscale_ssh : String
    ssh_state
  end

  property firewall_state : String = "off"
  getter firewall_changes = [] of Bool

  def vm_firewalls : String
    firewall_state
  end

  def set_vm_firewalls(on : Bool) : String
    @firewall_changes << on
    @firewall_state = on ? "on" : "off"
  end
end

private def live_host(name : String) : {Int64, LiveTabHost}
  id = SpecSupport.add_remote_host(name, "aa" * 32, "online")
  host = LiveTabHost.new(id, name)
  Hotdish::Hosts.register(host)
  {id, host}
end

private def tab_page(id : Int64, tab : String) : String
  HostIntakeBrowser.session.get("/hosts/#{id}/#{tab}").body
end

private def fresh(id : Int64, tab : String) : HostIntakeBrowser::Reply
  HostIntakeBrowser.session.get("/hosts/#{id}/#{tab}/fresh")
end

describe "host tabs that read from the host" do
  it "renders storage right away from nothing, then fills it from the fresh fragment and caches it" do
    id, host = live_host("disks")
    html = tab_page(id, "storage")
    host.smart_reads.should eq(0)
    html.should contain(%(data-host-live-url="/hosts/#{id}/storage/fresh"))
    html.should contain("</span>Checking</span>")
    html.should contain("Not checked yet.")
    html.should contain(%(src="/assets/js/hosts.js?v=))
    html.should_not contain("/dev/sda")

    reply = fresh(id, "storage")
    reply.status.should eq(200)
    reply.headers["Cache-Control"].should eq("no-store")
    reply.body.should contain("/dev/sda")
    reply.body.should contain("Checked just now.")
    reply.body.should contain("data-host-live")
    reply.body.should_not contain("data-host-live-url")
    reply.body.should_not contain("<html")
    reply.body.should_not contain("Host sections")
    host.smart_reads.should eq(1)

    Hotdish.db.writer.exec("UPDATE hosts SET smart_checked_at = unixepoch() - 7200 WHERE id = ?", id)
    cached = tab_page(id, "storage")
    host.smart_reads.should eq(1)
    cached.should contain("/dev/sda")
    cached.should contain("Checked 2 h ago.")
    cached.should contain("</span>Checking again</span>")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "keeps the cached drives and shows the error inline when the fresh read fails" do
    id, host = live_host("flaky")
    fresh(id, "storage")
    host.failure = "smartctl isn't installed"
    reply = fresh(id, "storage")
    reply.status.should eq(200)
    reply.body.should contain("Smartctl isn&#39;t installed. The results below are from the last check,")
    reply.body.should contain("/dev/sda")
    Hotdish::Hosts.unregister(id)
    gone = fresh(id, "storage").body
    gone.should contain("This host isn&#39;t connected, so the drives can&#39;t be read.")
    gone.should contain("/dev/sda")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "shows cached updates with Run full upgrade off until the fresh ones land" do
    id, host = live_host("patchy")
    empty = tab_page(id, "updates")
    host.update_reads.should eq(0)
    empty.should contain("Not checked yet.")
    empty.should contain(%(<button class="btn btn-outline-secondary" type="submit" disabled>Run full upgrade</button>))
    empty.should contain(%(id="modal_reboot"))
    empty.should contain(%(data-host-live-url="/hosts/#{id}/updates/fresh"))
    fresh_reply = fresh(id, "updates")
    fresh_reply.body.should contain("3 updates pending, 1 security fix.")
    fresh_reply.body.should contain("Reboot required")
    fresh_reply.body.should contain(%(<button class="btn btn-outline-secondary" type="submit">Run full upgrade</button>))
    fresh_reply.body.should_not contain(%(id="modal_reboot"))
    cached = tab_page(id, "updates")
    cached.should contain("3 updates pending, 1 security fix.")
    cached.should contain(%(<button class="btn btn-outline-secondary" type="submit" disabled>Run full upgrade</button>))
    host.update_reads.should eq(1)
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "shows the cached Tailscale SSH state with its switch off until the fresh check" do
    id, host = live_host("tailnet")
    host.ssh_state = "on"
    tab_page(id, "security").should contain("Not checked yet")
    fresh(id, "security").body.should contain(%(<button class="btn btn-sm btn-outline-secondary" type="submit">Turn off</button>))
    Hotdish::HostCache.tailscale_ssh(id).should eq("on")
    cached = tab_page(id, "security")
    cached.should contain(%(<span class="dot bg-success"></span>On</span>))
    cached.should contain(%(<button class="btn btn-sm btn-outline-secondary" type="submit" disabled>Turn off</button>))
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "shows each vm's disk use inside and on the host, and what every vm could grow to" do
    id, _ = live_host("diskuse")
    SpecSupport.add_vm(id, "full01")
    SpecSupport.add_vm(id, "quiet01")
    gb = 1024_i64 * 1024 * 1024
    now = Hotdish::Monitoring.now_unix
    Hotdish::Monitoring.store.store_guest_disks(id, "full01", [Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 5_i64 * gb, (4.8 * gb).to_i64)], now)
    Hotdish::Monitoring.store.store_host_disks(id, [Hotdish::HostTypes::VmDiskUsage.new("full01", 3_i64 * gb)], now)
    html = tab_page(id, "storage")
    html.should contain("VM disks")
    html.should contain(%(href="/vms/full01">full01</a>))
    html.should contain(%(<div class="progress-bar bg-danger" style="width: 96.0%"></div>))
    html.should contain("205 MB free")
    html.should contain("3 GB")
    html.should contain("Hot Dish reads this from inside the VM while it")
    html.should contain("VMs take 3 GB on this host and their disks can grow to 10 GB in total.")
  ensure
    Hotdish::Monitoring.store.clear
    Hotdish::Hosts.unregister(id) if id
  end

  it "keeps VM firewalls off until someone turns them on, and audits the switch" do
    id, host = live_host("fwhost")
    section = fresh(id, "security").body
    section.should contain("VM firewalls")
    section.should contain(%(<input type="hidden" name="on" value="1">))
    reply = HostIntakeBrowser.session.post("/hosts/#{id}/vm-firewalls", {"on" => "1"})
    reply.status.should eq(302)
    host.firewall_changes.should eq([true])
    Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'host.vm_firewalls' ORDER BY id DESC LIMIT 1", as: String).should contain("true")
    fresh(id, "security").body.should contain(%(<input type="hidden" name="on" value="0">))
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "says why VM firewalls can't go on and offers no switch" do
    id, host = live_host("dockerhost")
    host.firewall_state = "blocked:docker is installed and it drops forwarded traffic"
    section = fresh(id, "security").body
    section.should contain("Off, docker is installed and it drops forwarded traffic")
    section.should_not contain(%(action="/hosts/#{id}/vm-firewalls"))
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "only serves fresh fragments for the live tabs of a real host, and only when signed in" do
    id, _ = live_host("picky")
    fresh(id, "agent").status.should eq(404)
    fresh(id, "overview").status.should eq(404)
    fresh(999_i64, "storage").status.should eq(404)
    HostIntakeBrowser.new.get("/hosts/#{id}/storage/fresh").status.should_not eq(200)
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "never shows one host's cached results on another, and drops them when the host goes" do
    first, one = live_host("first")
    second, two = live_host("second")
    two.drives = [Hotdish::HostTypes::SmartReport.new("/dev/nvme9", false, "FAILED")]
    two.pending = Hotdish::HostTypes::PendingUpdates.new(42, 0, false, ["vim"])
    fresh(first, "storage")
    fresh(first, "updates")
    tab_page(second, "storage").should_not contain("/dev/sda")
    tab_page(second, "updates").should_not contain("3 updates pending")
    fresh(second, "storage").body.should contain("/dev/nvme9")
    tab_page(first, "storage").should_not contain("/dev/nvme9")
    tab_page(first, "storage").should contain("/dev/sda")
    Hotdish::Hosts.unregister(second)
    Hotdish::Web::Routes::Hosts.delete_host(second)
    Hotdish::HostCache.smart(second).should be_nil
    reused = SpecSupport.add_remote_host("third", "bb" * 32, "online")
    reused.should eq(second)
    Hotdish::HostCache.smart(reused).should be_nil
    Hotdish::HostCache.updates(reused).should be_nil
    tab_page(reused, "storage").should_not contain("/dev/nvme9")
    Hotdish::HostCache.smart(first).not_nil![0].map(&.device).should eq(["/dev/sda"])
    Hotdish::HostCache.clear(first)
    Hotdish::HostCache.smart(first).should be_nil
    Hotdish::HostCache.updates(first).should be_nil
    one.smart_reads.should eq(1)
  ensure
    Hotdish::Hosts.unregister(first) if first
    Hotdish::Hosts.unregister(second) if second
  end
end

describe "moved host settings and old tab urls" do
  it "sends old tab urls and moved tabs to their paths for good" do
    browser = HostIntakeBrowser.session
    {
      "/hosts/1?tab=hardware"                => "/hosts/1#hardware",
      "/hosts/1/hardware"                    => "/hosts/1#hardware",
      "/hosts/1?tab=bandwidth&month=2026-11" => "/hosts/1/charts?month=2026-11#bandwidth",
      "/hosts/1/bandwidth?month=2026-11"     => "/hosts/1/charts?month=2026-11#bandwidth",
      "/hosts/1?tab=charts&range=6h"         => "/hosts/1/charts?range=6h",
      "/hosts/1?tab=maintenance"             => "/hosts/1/security",
      "/hosts/1/maintenance"                 => "/hosts/1/security",
      "/hosts/1?tab=updates"                 => "/hosts/1/updates",
      "/hosts/1?tab=settings"                => "/hosts/1/settings",
      "/hosts/1?tab=overview"                => "/hosts/1",
      "/hosts/1/overview"                    => "/hosts/1",
      "/hosts/1?tab=nope"                    => "/hosts/1",
    }.each do |from, to|
      reply = browser.get(from)
      reply.status.should eq(301)
      reply.headers["Location"].should eq(to)
    end
    charts = browser.get("/hosts/1/charts")
    charts.status.should eq(200)
    charts.body.should contain(%(<section id="bandwidth">))
    charts.body.should contain("data-bandwidth-chart")
    charts.body.should contain("js/monitoring.js")
    charts.body.should contain(%(action="/hosts/1/charts"))
    charts.body.should_not contain(%(name="tab"))
    charts.body.should_not contain(">Bandwidth</a>")
    browser.get("/hosts/1/agent").status.should eq(200)
    missing = browser.get("/hosts/1/nope")
    missing.status.should eq(404)
    missing.body.should contain("have that page")
    browser.get("/hosts/1/storage/fresh").status.should eq(200)
    browser.get("/hosts/1/agent/fresh").status.should eq(404)
    ["/hosts/1/terminal", "/hosts/1/bring-in"].each do |path|
      browser.get(path).body.should_not contain("have that page")
    end
  end

  it "comes back to the Settings tab after saving the S3 key from the host page" do
    id = SpecSupport.add_remote_host("bucket", "aa" * 32, "online")
    reply = HostIntakeBrowser.session.post("/hosts/#{id}/s3", {"back" => "host", "s3_prefix" => "bucket"})
    reply.status.should eq(302)
    reply.headers["Location"].should eq("/hosts/#{id}/settings")
    listed = HostIntakeBrowser.session.post("/hosts/#{id}/s3", {"s3_prefix" => "bucket"})
    listed.headers["Location"].should eq("/hosts")
  end

  it "shows the No new VMs badge on the hosts list and the host page" do
    Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = 0 WHERE id = 1")
    browser = HostIntakeBrowser.session
    browser.get("/hosts").body.should contain(%(href="/hosts/1/settings">No new VMs</a>))
    browser.get("/hosts/1").body.should contain(%(>No new VMs</span>))
  end
end
