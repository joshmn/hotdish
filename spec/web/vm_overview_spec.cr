require "./support/http"

private def overview(vm : Hotdish::VMs::VM, state : String = "running", range : String = "24h", since : Int64? = nil) : String
  page = Hotdish::Web::Presenters::VmPage.new(vm, "overview", range)
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = state
  page.state_since = since
  page.charts = Hotdish::Web::Presenters::VMPresenter.overview_charts(vm, range)
  WebSpec.render_vm_show(page)
end

describe "vm overview" do
  it "renders two charts with a summary, the markers url and the period group" do
    html = overview(WebSpec.vm)
    html.should contain("data-vm-charts")
    html.should contain(%(data-vm="web01"))
    html.should contain(%(data-range="24h"))
    html.scan("data-chart-summary").size.should eq(2)
    html.scan(%(data-markers-url="/api/v1/vms/web01/events")).size.should eq(2)
    html.should contain(%(data-chart-title="CPU"))
    html.should contain(%(data-chart-title="Network"))
    html.should contain("net_tx")
    html.should contain("net_rx")
    html.should contain("metric=cpu")
    html.should contain("range=24h")
    html.should contain(%(<form class="ms-auto" method="get" action="/vms/web01" data-chart-period-form>))
    {"1h" => "1 h", "24h" => "24 h", "7d" => "7 d", "30d" => "30 d", "90d" => "90 d"}.each do |key, label|
      html.should contain(%(name="range" value="#{key}"))
      html.should contain(%(data-chart-range="#{key}">#{label}</button>))
    end
    html.should contain(%(class="btn btn-outline-secondary active" type="submit" name="range" value="24h" aria-pressed="true"))
    html.should contain(%(aria-pressed="false" data-chart-range="1h"))
    html.should contain(%(href="/vms/web01/monitoring">Monitoring tab</a>))
    html.should_not contain("data-spark")
    html.should_not contain("Right now")
  end

  it "marks the chosen period and carries a custom range" do
    overview(WebSpec.vm, range: "7d").should contain(%(class="btn btn-outline-secondary active" type="submit" name="range" value="7d" aria-pressed="true"))
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, "overview", "custom")
    page.range_from = 1_700_000_000_i64
    page.range_to = 1_700_003_600_i64
    page.state = "running"
    page.charts = Hotdish::Web::Presenters::VMPresenter.overview_charts(page.vm, "custom", 1_700_000_000_i64, 1_700_003_600_i64)
    html = WebSpec.render_vm_show(page)
    html.should contain(%(data-range="custom" data-from="1700000000" data-to="1700003600"))
    html.should contain("from=1700000000")
  end

  it "shows the connect box with the tailscale address and a copy button" do
    html = overview(WebSpec.vm)
    html.should contain(%(<h2 class="h5 mb-3">Connect</h2>))
    html.should contain(%(id="vm_ssh_command" type="text" readonly value="ssh ubuntu@100.64.0.9"))
    html.should contain(%(data-copy="#vm_ssh_command">Copy</button>))
    html.should contain("The guest baseline is on, so SSH only answers over Tailscale.")
    html.should_not contain("no Tailscale address yet")
  end

  it "names the keys the VM was created with in the connect box" do
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'keyed', '52:54:00:aa:bb:cc', 1, 2, 4096, 40, 'ready')")
    id = Hotdish::VMs::Repo.find_by_name!("keyed").id
    vm = WebSpec.vm("keyed", id: id)
    overview(vm).should_not contain("is on the VM")
    key = Hotdish::SSHKeys::Key.new(1_i64, "laptop-2024", "ssh-ed25519 AAAA", "SHA256:one", 0_i64)
    Hotdish.db.transaction { |conn| Hotdish::SSHKeys.record_for_vm(conn, id, [key]) }
    overview(vm).should contain(%(The guest baseline is on, so SSH only answers over Tailscale. Your key &quot;laptop-2024&quot; is on the VM.))
    other = Hotdish::SSHKeys::Key.new(2_i64, "desktop", "ssh-ed25519 BBBB", "SHA256:two", 0_i64)
    Hotdish.db.transaction { |conn| Hotdish::SSHKeys.record_for_vm(conn, id, [other]) }
    Hotdish::Web::Presenters::VMDetails.new(Hotdish::Web::Presenters::VmPage.new(vm, "overview", "24h")).key_note.should eq(%(Your keys "desktop" and "laptop-2024" are on the VM.))
  end

  it "falls back to the public address, then ipv6, and offers no command when baseline has no tailscale address" do
    blocked = overview(WebSpec.vm.copy_with(tailscale_ip: nil))
    blocked.should_not contain("ssh ubuntu@10.0.0.5")
    blocked.should contain("SSH only answers over Tailscale. This VM has no Tailscale address yet")
    public = overview(WebSpec.vm.copy_with(tailscale_ip: nil, baseline: false))
    public.should contain(%(value="ssh ubuntu@10.0.0.5"))
    v6 = overview(WebSpec.vm.copy_with(tailscale_ip: nil, ip_address: nil, ipv6_address: "2001:db8::5", baseline: false))
    v6.should contain(%(value="ssh ubuntu@2001:db8::5"))
  end

  it "leaves the baseline line out when the baseline is off" do
    html = overview(WebSpec.vm.copy_with(baseline: false))
    html.should contain(%(value="ssh ubuntu@100.64.0.9"))
    html.should_not contain("SSH only answers")
  end

  it "hides the connect box when the VM isn't running or has no address" do
    overview(WebSpec.vm, "shut_off").should_not contain("vm_ssh_command")
    overview(WebSpec.vm, "failed").should_not contain("vm_ssh_command")
    overview(WebSpec.vm.copy_with(tailscale_ip: nil, ip_address: nil)).should_not contain("vm_ssh_command")
    overview(WebSpec.vm.copy_with(tailscale_ip: nil, ip_address: nil, baseline: false)).should_not contain(">Connect</h2>")
  end

  it "lays the header out as one strip with a More menu" do
    html = overview(WebSpec.vm)
    html.should contain(%(<dl class="row row-cols-2 row-cols-md-4 g-3 mb-4">))
    html.scan(%(<div class="col col-xl"><dt>)).size.should eq(7)
    html.should contain(">More</button>")
    html.should contain(%(href="/vms/web01/settings/manage#move">Move to another host</a>))
    html.should contain(%(href="/vms/web01/settings/manage#reinstall">Reinstall</a>))
    html.should contain(%(href="/vms/web01/settings/manage#delete">Delete</a>))
  end

  it "gives each chart its own heading, a running average for cpu and the month's traffic for network" do
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, "overview", "24h")
    page.state = "running"
    page.charts = Hotdish::Web::Presenters::VMPresenter.overview_charts(page.vm, "24h")
    page.month_out_bytes = 412.0 * 1024 ** 3
    html = WebSpec.render_vm_show(page)
    html.should contain(%(<h2 class="h5 mb-0">CPU</h2>))
    html.should contain(%(<h2 class="h5 mb-0">Network</h2>))
    html.should_not contain(">Usage</h2>")
    html.should contain(%(<span class="ms-auto text-body-secondary small">412 GB out this month</span>))
    html.should contain("data-stats-average")
    html.should contain(%(data-series-offset="1"))
    html.should contain("Hover a dashed line to see what happened.")
  end

  it "offers the public address when tailscale is the default and the baseline is off" do
    html = overview(WebSpec.vm.copy_with(baseline: false))
    html.should contain(%(data-connect-swap="#vm_ssh_command" data-command="ssh ubuntu@10.0.0.5" data-other-label="Use Tailscale">Use public IP</button>))
    overview(WebSpec.vm).should_not contain("Use public IP")
    overview(WebSpec.vm.copy_with(baseline: false, ip_address: nil)).should_not contain("Use public IP")
  end

  it "fills the backups box with what's kept and the last drill" do
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, "overview", "24h")
    page.state = "running"
    html = WebSpec.render_vm_show(page)
    html.should contain(%(<a href="/vms/web01/protect#backups">Manage</a>))
    html.should contain(%(<dt class="col-5">Keeping</dt>))
    html.should contain(%(<dt class="col-5">Last drill</dt>))
    html.should contain(%(<dd class="col-7 mb-0 text-body-secondary">Never</dd>))
    html.should_not contain(">Activity</h2>")
    html.should_not contain(">Limits</h2>")
  end

  it "escapes the login user in the ssh command" do
    html = overview(WebSpec.vm.copy_with(username: WebSpec::XSS))
    html.should_not contain("<script>alert")
    html.should contain("ssh &lt;script&gt;alert(1)&lt;/script&gt;@100.64.0.9")
  end
end

describe "vm header time in state" do
  it "shows how long the VM has been in its state" do
    now = Time.utc.to_unix
    html = overview(WebSpec.vm, since: now - 41 * 86_400 - 60)
    html.should contain(%(<span class="text-body-secondary" data-vm-since>, 41 days</span>))
    html.should contain(%(</span></span><span class="text-body-secondary" data-vm-since>))
  end

  it "shows nothing extra without a state change time" do
    overview(WebSpec.vm, since: nil).should_not contain("data-vm-since>")
  end

  it "formats the duration compactly" do
    page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, "overview")
    now = 1_800_000_000_i64
    page.state_duration(now).should be_nil
    {
               10_i64 => "under a minute",
              120_i64 => "2 min",
            3_599_i64 => "59 min",
            3_600_i64 => "1 h",
           86_399_i64 => "23 h",
           86_400_i64 => "1 day",
      41_i64 * 86_400 => "41 days",
    }.each do |age, text|
      page.state_since = now - age
      page.state_duration(now).should eq(text)
    end
    page.state_since = now + 500
    page.state_duration(now).should eq("under a minute")
  end
end

describe "vm overview over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "defaults the overview to 24 hours and keeps the monitoring tab on its own default" do
    WebHttp.vm("web01")
    browser = WebBrowser.session
    browser.get("/vms/web01").body.should contain(%(data-range="1h"))
    Hotdish.db.writer.exec("UPDATE vms SET created_at = created_at - 200000 WHERE name = 'web01'")
    body = browser.get("/vms/web01").body
    body.should contain(%(data-range="24h"))
    body.should contain("range=24h")
    browser.get("/vms/web01?range=30d").body.should contain(%(data-range="30d"))
    browser.get("/vms/web01/monitoring").body.should contain(%(data-range="1h"))
  end

  it "loads the state change time into the header" do
    vm = WebHttp.vm("web01")
    Hotdish.db.writer.exec("UPDATE vms SET state_changed_at = ? WHERE id = ?", Time.utc.to_unix - 3 * 86_400 - 5, vm.id)
    browser = WebBrowser.session
    browser.get("/vms/web01").body.should contain(", 3 days</span>")
    browser.get("/vms/web01/monitoring").body.should contain(", 3 days</span>")
    Hotdish.db.writer.exec("UPDATE vms SET state_changed_at = NULL WHERE id = ?", vm.id)
    browser.get("/vms/web01").body.should_not contain("data-vm-since>")
  end
end

describe "connect command for an ISO install" do
  it "has nothing to offer without a login name" do
    vm = WebSpec.vm.copy_with(username: "", ip_address: "10.0.0.5")
    Hotdish::Web::Presenters::VmPage.new(vm, "overview").connect_command.should be_nil
  end
end
