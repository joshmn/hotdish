require "./support/all"
require "../../src/hotdish/web/error_pages"

private XSS     = WebSpec::XSS
private ESCAPED = "&lt;script&gt;alert(1)&lt;/script&gt;"

private def clean(html : String) : Nil
  html.should_not contain("<script>alert")
  html.should contain(ESCAPED)
end

private def page(vm : Hotdish::VMs::VM, tab : String, state : String = "running") : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, tab)
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = state
  page.backups_tab = backups_tab(vm) if tab == "protect"
  page
end

private def setup_page(vm : Hotdish::VMs::VM) : Hotdish::Web::Presenters::VmPage
  pg = page(vm, "settings")
  pg.section = "setup"
  pg
end

private def backup(id : Int64 = 1_i64, kind : String = "manual", status : String = "succeeded", manifest : String? = "{}", error : String? = nil) : Hotdish::Backups::Backup
  Hotdish::Backups::Backup.new(id, 1_i64, 1_i64, "web01", kind, "hotdish/web01/20261101T030000Z-#{id}/", status, 1_048_576_i64, "0" * 64, 65_000_i64, manifest, error, nil, 1_700_000_000_i64, 1_700_000_065_i64)
end

private def backups_tab(vm : Hotdish::VMs::VM, items = [] of Hotdish::Web::Presenters::BackupsPresenter::Item, s3 : Bool = true, key : Bool = true, address : String? = "10.0.0.21", hosts : Array(Hotdish::Web::Presenters::BackupsPresenter::HostChoice)? = nil) : Hotdish::Web::Presenters::BackupsPresenter::Tab
  readiness = Hotdish::Web::Presenters::BackupsPresenter::Readiness.new(s3, false, key, 1_i64)
  choices = hosts || [Hotdish::Web::Presenters::BackupsPresenter::HostChoice.new(1_i64, "local"), Hotdish::Web::Presenters::BackupsPresenter::HostChoice.new(2_i64, "rack")]
  free = address ? [Hotdish::Web::Presenters::BackupsPresenter::FreeIp.new(address, 1_i64, "10.0.0.0/24"), Hotdish::Web::Presenters::BackupsPresenter::FreeIp.new("10.2.0.5", 2_i64, "10.2.0.0/24", 30)] : [] of Hotdish::Web::Presenters::BackupsPresenter::FreeIp
  Hotdish::Web::Presenters::BackupsPresenter::Tab.new(vm, readiness, items, Hotdish::Backups::Schedule.default(vm.id), 1_700_100_000_i64, nil, choices, 1_i64, free, false, "web01-restored")
end

describe "vm list" do
  it "renders rows, filters and the new VM button" do
    vm = WebSpec.vm
    html = WebSpec.render_vms_index([WebSpec.row(vm)], states: ["running", "failed"], state_filter: "failed", filtered: true)
    html.should contain(%(href="/vms/new"))
    html.should contain(%(href="/vms/web01"))
    html.should contain("10.0.0.5")
    html.should contain("100.64.0.9")
    html.should contain(%(<input type="hidden" name="state" value="failed">))
    html.should contain("Clear")
    html.should_not contain("filter_host")
  end

  it "shows the view tabs with counts and marks the current one" do
    running = WebSpec.row(WebSpec.vm)
    stopped = WebSpec.row(WebSpec.vm(name: "db01", id: 2_i64), "shut_off")
    failed_backup = Hotdish::Web::Presenters::VmRow.new(WebSpec.vm(name: "mail", id: 3_i64), "local", "ubuntu-24.04", "running", nil, 1_699_990_000_i64, nil, true)
    html = WebSpec.render_vms_index([running, stopped, failed_backup], view: "attention", filtered: true)
    html.should contain(%(<a class="nav-link active" href="/vms?view=attention" aria-current="page">Needs attention <span class="text-body-secondary fw-normal">1</span></a>))
    html.should contain(%(href="/vms?view=running">Running <span class="text-body-secondary fw-normal">2</span>))
    html.should contain(%(href="/vms?view=stopped">Stopped <span class="text-body-secondary fw-normal">1</span>))
    html.should contain(%(<span class="dot bg-secondary"></span>Stopped))
    html.should contain("text-danger-emphasis text-nowrap\">Failed</td>")
  end

  it "keeps the search text and the other filters in the tab links" do
    html = WebSpec.render_vms_index([WebSpec.row(WebSpec.vm)], query: "web", filtered: true)
    html.should contain(%(value="web"))
    html.should contain(%(href="/vms?q=web&amp;view=running"))
    html.should contain(%(href="/vms?q=web"))
  end

  it "shows the host filter and column with more than one host" do
    html = WebSpec.render_vms_index([WebSpec.row(WebSpec.vm)], hosts: [WebSpec.host, WebSpec.host("pv1", "remote", id: 2_i64)])
    html.should contain("filter_host")
    html.should contain("pv1")
  end

  it "escapes user data" do
    html = WebSpec.render_vms_index([WebSpec.row(WebSpec.vm(name: XSS, ip: XSS))])
    clean(html)
  end

  it "lists VMs on the hosts that hot dish doesn't manage, escaped" do
    domain = Hotdish::HostTypes::DomainInfo.new(XSS, "uuid-x", Hotdish::HostTypes::DomainState::Running, 2, 4194304_i64, 4194304_i64, true, true)
    left = Hotdish::VMs::Import::Ignored.new(1_i64, "uuid-w", "windows", "josh", 1_700_000_000_i64)
    html = WebSpec.render_vms_index([WebSpec.row(WebSpec.vm)], outside: [{WebSpec.host, domain}], left_alone: [left])
    html.should contain("On your hosts, not in Hot Dish")
    html.should contain("/hosts/1/bring-in")
    html.should contain("Leave alone")
    html.should contain("List it again")
    clean(html)
  end

  it "says so when there are no VMs" do
    WebSpec.render_vms_index([] of Hotdish::Web::Presenters::VmRow).should contain("No VMs yet")
  end
end

describe "new vm form" do
  it "renders the fields, csrf and every system as a tile" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults)
    html.should contain(%(name="_csrf" value="csrf-token-value"))
    html.should contain(%(action="/vms"))
    html.should_not contain(%(<select class="form-select" id="vm_os"))
    html.should match(/value="ubuntu-24\.04"[^>]* data-os-choice data-label="Ubuntu 24\.04 LTS" checked>/)
    html.should match(/value="almalinux-9"[^>]* data-os-choice/)
    html.should match(/value="fedora-45"[^>]* data-os-choice/)
    html.scan(/value="ubuntu-24\.04"/).size.should eq(1)
    html.should contain("Lowercase letters, numbers and hyphens. It's also the hostname.")
    html.should contain(%(on a host waits while that host downloads it.</span> <a href="/vms/new/iso">Install from an ISO instead</a>))
    html.should contain(%(name="vcpus"))
    html.should contain(%(name="ram"))
    html.should contain(%(name="disk"))
    html.should contain(%(name="baseline"))
    html.should contain(%(name="protected"))
    html.should contain(%(name="ssh_key_ids[]"))
    html.should contain("10.0.0.20")
    html.should_not contain("vm_host")
  end

  it "offers size cards, the review card and an advanced section" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(vcpus: "4", ram: "8G", disk: "80G"))
    html.should contain(%(<option value="large" data-vcpus="4" data-ram="8G" data-disk="80G" selected>Large: 4 vCPU, 8 GB, 80 GB</option>))
    html.should contain(%(<div class="row g-3 mt-1 d-none" data-size-custom>))
    html.should contain(%(<button class="btn btn-primary w-100" type="submit" form="new_vm_form">Create VM</button>))
    html.should contain(%(data-review="size">4 vCPU, 8 GB, 80 GB</dd>))
    html.should contain(%(data-review="address">10.0.0.20</dd>))
    html.should contain(%( collapsed" type="button" data-bs-toggle="collapse"))
    html.should contain(%(<span>Edit</span></button>))
    html.should_not contain("accordion")
    html.should_not contain(%(href="/vms">Cancel</a>))
    html.should contain(%(<div class="form-text text-center mt-2">Usually ready in about a minute</div>))
    html.should contain(%(<details class="mt-3 border-top pt-3 d-none" open data-terminal>))
    custom = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(vcpus: "3"))
    custom.should contain(%(<option value="custom" selected>Custom, pick your own</option>))
    custom.should contain(%(<div class="row g-3 mt-1" data-size-custom>))
  end

  it "opens only the section an error is about" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, ["Not enough RAM."])
    html.scan(/class="collapse show"/).size.should eq(0)
    html.scan(/ collapsed" type="button" data-bs-toggle="collapse"/).size.should eq(7)
    password = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, ["type a password"])
    password.should contain(%(<div id="setting_password" class="collapse show">))
    password.should contain(%(<div id="setting_addresses" class="collapse">))
    password.scan(/class="collapse show"/).size.should eq(1)
    both = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, ["no firewall named web", "10.0.0.9 isn't in any online host's IP pool"])
    both.should contain(%(<div id="setting_firewall" class="collapse show">))
    both.should contain(%(<div id="setting_addresses" class="collapse show">))
    both.scan(/class="collapse show"/).size.should eq(2)
  end

  it "has one collapse row per setting with its current value as a summary" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(password_mode: "generate"))
    ["ssh_keys", "addresses", "private_networks", "firewall", "startup", "password", "protection"].each do |key|
      html.should contain(%(data-bs-target="#setting_#{key}"))
      html.should contain(%(data-setting-summary="#{key}"))
    end
    html.should contain(%(data-setting-summary="ssh_keys">laptop</span>))
    html.should contain(%(data-setting-summary="password">Generated, shown once</span>))
    html.should contain(%(data-setting-summary="firewall">None, all incoming traffic</span>))
    html.should contain(%(data-setting-summary="protection">On</span>))
    html.should contain(%(data-next-address="10.0.0.20"><span class="font-monospace" data-summary-address>10.0.0.20</span><span data-summary-rest> and an IPv6 from the host&#39;s block</span></span>))
    v4 = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(ip_version: "ipv4", extra_ipv4: "2"))
    v4.should contain(%(data-summary-address>10.0.0.20</span><span data-summary-rest> only, no IPv6, plus 2 extra</span>))
    v6 = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(ip_version: "ipv6"))
    v6.should contain(%(data-summary-address></span><span data-summary-rest>An IPv6 from the host&#39;s block, no IPv4</span>))
    html.should_not contain("Advanced:")
  end

  it "shows the systems as tiles with a radio, the family and the version" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults)
    html.should contain(%(data-os-tiles))
    html.should match(/<input class="form-check-input me-2" type="radio" name="os" id="vm_os_0" value="ubuntu-24.04" autocomplete="off" data-os-choice data-label="Ubuntu 24.04 LTS" checked>Ubuntu\n/)
    html.should contain(%(<span class="d-block small text-body-secondary ps-4">24.04 LTS</span>))
    html.should contain(%(<label class="choice-tile d-block h-100 rounded px-3 py-2" for="vm_os_0">))
    html.scan(/name="os"/).size.should eq(9)
    picked = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(os: "debian-13"))
    picked.should match(/value="debian-13"[^>]* data-os-choice[^>]* checked/)
    picked.should_not match(/value="ubuntu-24.04"[^>]* checked/)
  end

  it "keeps the host picker out of the page with one host and shows radios with more" do
    WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults).should_not contain(%(name="host_id"))
    hosts = [WebSpec.host, WebSpec.host("pv1", "remote", id: 2_i64), WebSpec.host("pv2", "remote", "offline", id: 3_i64)]
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults.copy_with(host_id: 2_i64), hosts: hosts)
    html.should contain(%(<fieldset class="mb-4" data-host-select>))
    html.should contain(%(type="radio" name="host_id" id="vm_host_auto" value=""))
    html.should match(/type="radio" name="host_id" id="vm_host_2" value="2"[^>]* checked/)
    html.should match(/type="radio" name="host_id" id="vm_host_3" value="3"[^>]* disabled/)
    html.should contain("Pick for me")
    html.should_not contain(%(<select class="form-select" id="vm_host"))
  end

  it "explains each host from the placement and names the pick" do
    hosts = [WebSpec.host, WebSpec.host("pv1", "remote", id: 2_i64)]
    entries = [
      Hotdish::Web::Presenters::PlacementPresenter::Entry.new(1_i64, "local", false, true, "full", "41 GB disk free, not enough for 40 GB", "2 vCPU, 4 GB memory, 41 GB disk free", nil, nil, nil, nil, nil, nil, false),
      Hotdish::Web::Presenters::PlacementPresenter::Entry.new(2_i64, "pv1", true, true, "ok", nil, "22 vCPU, 34 GB memory, 700 GB disk free", "Last checked 12 min ago", nil, nil, nil, nil, nil, true),
    ]
    placement = Hotdish::Web::Presenters::PlacementPresenter::Result.new(entries, 2_i64)
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, hosts: hosts, placement: placement)
    html.should contain("goes to pv1, the one with the most room")
    html.should contain(%(data-host-info>41 GB disk free, not enough for 40 GB</span>))
    html.should contain(%(data-host-info>22 vCPU, 34 GB memory, 700 GB disk free. Last checked 12 min ago</span>))
    html.should contain(%(data-review="host">pv1, best fit</dd>))
    none = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, hosts: hosts, placement: Hotdish::Web::Presenters::PlacementPresenter::Result.new(entries, nil))
    none.should contain("no host has room for this size")
  end

  it "draws the after bars from the placement and keeps a terminal block" do
    shares_now = Hotdish::Web::Presenters::PlacementPresenter::Shares.new(50.0, 40.0, 30.0)
    shares_after = Hotdish::Web::Presenters::PlacementPresenter::Shares.new(55.0, 50.0, 40.0)
    left = Hotdish::Web::Presenters::PlacementPresenter::Free.new(8_i64, 30_i64 * 1024, 300_i64)
    entry = Hotdish::Web::Presenters::PlacementPresenter::Entry.new(1_i64, "local", true, true, "ok", nil, "summary", nil, left, left, shares_now, shares_after, 1_700_000_000_i64, false)
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, placement: Hotdish::Web::Presenters::PlacementPresenter::Result.new([entry], 1_i64))
    html.should contain(%(<span data-after-host>local</span> after this VM))
    html.should_not contain("progress-stacked")
    html.should contain(%(<dt class="col-6 fw-normal text-body-secondary">Memory free</dt><dd class="col-6 text-end mb-1" data-after-left="ram">30 GB</dd>))
    html.should contain(%(data-terminal))
    html.should contain(%(data-terminal-copy))
    html.should contain(%(data-review="name"))
    WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults).should contain(%(class="border-top pt-3 mb-3 d-none" data-after))
  end

  it "offers startup scripts as checkboxes and keeps the picked ones" do
    scripts = [
      Hotdish::VMs::Script.new(3_i64, "10-rails", "echo", false, 0_i64, 0_i64),
      Hotdish::VMs::Script.new(4_i64, "20-redis", "echo", false, 0_i64, 0_i64),
    ]
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, saved_scripts: scripts)
    html.should contain(%(name="script_ids[]" value="3"))
    html.should contain("in name order. Prefix names with 10-, 20- and so on to control the order.")
    html.should_not match(/name="script_ids\[\]" value="\d"[^>]* checked/)
    picked = Hotdish::Web::Forms::CreateForm.from_fields(Hotdish::Web::Params.from_form(HTTP::Params.parse("name=a&script_ids%5B%5D=4")))
    picked_html = WebSpec.render_vms_new(picked, saved_scripts: scripts)
    picked_html.should match(/name="script_ids\[\]" value="4"[^>]* checked/)
    picked_html.should_not match(/name="script_ids\[\]" value="3"[^>]* checked/)
  end

  it "checks every SSH key by default and honors a narrowed list" do
    WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults).should match(/name="ssh_key_ids\[\]" value="1"[^>]* checked/)
    narrowed = Hotdish::Web::Forms::CreateForm.from_fields(Hotdish::Web::Params.from_form(HTTP::Params.parse("name=a&ssh_keys_sent=1")))
    WebSpec.render_vms_new(narrowed).should_not match(/name="ssh_key_ids\[\]" value="1"[^>]* checked/)
  end

  it "shows the host select with more than one host" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, hosts: [WebSpec.host, WebSpec.host("pv1", "remote", id: 2_i64)])
    html.should contain(%(name="host_id"))
    html.should contain("pv1")
  end

  it "lists capacity reasons as a list and a single error as text" do
    many = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, ["Not enough RAM.", "Not enough disk."])
    many.should contain("<li>Not enough RAM.</li>")
    many.should contain("<li>Not enough disk.</li>")
    one = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, ["The IP pool has no free addresses left."])
    one.should contain("The IP pool has no free addresses left.")
    one.should_not contain("<li>")
  end

  it "keeps typed values and escapes them" do
    form = Hotdish::Web::Forms::CreateForm.from_fields(Hotdish::Web::Params.from_form(HTTP::Params.parse("name=#{URI.encode_www_form(XSS)}")))
    clean(WebSpec.render_vms_new(form))
  end

  it "offers private networks with the host they live on" do
    choices = [Hotdish::Web::Presenters::PrivateChoice.new(3_i64, "backend", 2_i64, "10.200.3.0/24")]
    hosts = [WebSpec.host, WebSpec.host("pv1", "remote", id: 2_i64)]
    form = Hotdish::Web::Forms::CreateForm.defaults.copy_with(private_network_ids: [3_i64])
    html = WebSpec.render_vms_new(form, hosts: hosts, private_choices: choices)
    html.should match(/name="private_network_ids\[\]" value="3"[^>]* checked/)
    html.should contain(%(data-private-network data-host-id="2"))
    html.should contain("on pv1")
    html.should_not contain("10.200.3.0/24")
  end

  it "says there are no private networks yet" do
    WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults).should contain("No private networks yet")
  end

  it "disables picking when no addresses are free" do
    html = WebSpec.render_vms_new(Hotdish::Web::Forms::CreateForm.defaults, free_addresses: [] of Hotdish::Web::Presenters::FreeAddress)
    html.should contain("There are no free IPv4 addresses")
    html.should match(/id="vm_ip_pick"[^>]* disabled/)
  end
end

describe "vm page" do
  it "renders the overview with power buttons, protection and charts" do
    vm = WebSpec.vm(notes: XSS)
    pg = page(vm, "overview")
    pg.charts = Hotdish::Web::Presenters::VMPresenter.overview_charts(vm, "24h")
    html = WebSpec.render_vm_show(pg)
    html.should contain(">web01</h1>")
    html.should contain(%(action="/vms/web01/stop"))
    html.should contain(%(action="/vms/web01/force-off"))
    html.should contain(%(action="/vms/web01/reboot"))
    html.should_not contain(%(action="/vms/web01/start"))
    html.should_not contain(%(data-protect-switch))
    html.should_not contain(%(<h2 class="h5 mb-3">Details</h2>))
    html.should_not contain(%(action="/vms/web01/notes"))
    html.should contain(%(data-chart-title="CPU"))
    html.should_not contain("data-spark")
    html.should contain("ubuntu")
    html.should contain("100.64.0.9")
    html.should_not contain("<script>alert")
    details = page(vm, "settings")
    clean(WebSpec.render_vm_show(details))
    html.should contain(%(<button class="dropdown-item" type="submit" disabled>Stop</button>))
    html.should contain(%(<button class="dropdown-item" type="submit" disabled>Force off</button>))
    html.should contain(%(<span class="dot bg-success"></span>Running))
    html.should contain(%(data-vm-state="web01"))
    html.should contain(%(<span class="badge bg-body-secondary text-body-secondary border">Protected</span>))
    html.should contain(%(<dt>Last backup</dt>))
    html.should contain("Open terminal")
  end

  it "builds the six tabs and keeps the old keys as aliases" do
    html = WebSpec.render_vm_show(page(WebSpec.vm, "overview"))
    ["Overview", "Monitoring", "Console", "Network", "Protect", "Settings"].each { |label| html.should contain(">#{label}</a>") }
    html.should_not contain(">History</a>")
    html.should_not contain(">Run command</a>")
    html.should contain(%(href="/vms/web01/protect"))
    {"charts" => "monitoring", "backups" => "protect", "snapshots" => "protect", "history" => "overview", "run" => "settings"}.each do |old, current|
      Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, old).tab.should eq(current)
    end
    Hotdish::Web::Presenters::VmPage.new(WebSpec.vm, "run").section.should eq("setup")
    Hotdish::Web::Presenters::VMPresenter.tab_path("web01", "snapshots").should eq("/vms/web01/protect")
    Hotdish::Web::Presenters::VMPresenter.tab_path("web01", "run").should eq("/vms/web01/settings/setup")
    Hotdish::Web::Presenters::VMPresenter.tab_path("web01", "history").should eq("/vms/web01")
    Hotdish::Web::Presenters::VMPresenter.tab_path("web01", "bogus").should eq("/vms/web01")
  end

  it "shows a failed latest backup in the strip and the backups summary" do
    pg = page(WebSpec.vm, "overview")
    pg.last_backup = backup(2_i64, "scheduled", "failed", nil, "boom")
    html = WebSpec.render_vm_show(pg)
    html.scan(/text-danger-emphasis">Failed /).size.should eq(2)
  end

  it "lists the latest activity as events with job links, who did it and failures in red" do
    pg = page(WebSpec.vm, "history")
    pg.activity = [
      Hotdish::Web::Presenters::ActivityRow.new(1_700_000_300_i64, "Backup", "", "/jobs/9", "succeeded", "schedule", nil),
      Hotdish::Web::Presenters::ActivityRow.new(1_700_000_200_i64, XSS, "", nil, "ok", "admin", "203.0.113.9"),
      Hotdish::Web::Presenters::ActivityRow.new(1_700_000_100_i64, "Run command failed", "", nil, "failed", "admin", nil),
    ] + (1..4).map { |index| Hotdish::Web::Presenters::ActivityRow.new(1_600_000_000_i64 - index, "Old #{index}", "", nil, "ok", "admin", nil) }
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(<h2 class="h5 mb-0">Events</h2>))
    html.should contain(%(href="/audit?target=web01">Audit log</a>))
    html.should contain(%(<a class="link-body-emphasis" href="/jobs/9">Backup</a></span>))
    html.should contain(%(<span class="text-body-secondary">by admin from 203.0.113.9</span>))
    html.should contain(%(<span class="text-danger-emphasis">Run command failed <span class="text-body-secondary">by admin</span>))
    html.should contain("Old 1")
    html.should contain("Old 2")
    html.should_not contain("Old 3")
    html.should_not contain("by schedule")
    clean(html)
  end

  it "says when things happened in short local times" do
    now = Time.local(2026, 12, 8, 14, 0, 0)
    Hotdish::Web::Presenters::VmPage.event_when(Time.local(2026, 12, 8, 9, 12, 0).to_unix, now).should eq("Today 09:12")
    Hotdish::Web::Presenters::VmPage.event_when(Time.local(2026, 12, 7, 16, 15, 0).to_unix, now).should eq("Yest. 16:15")
    Hotdish::Web::Presenters::VmPage.event_when(Time.local(2026, 12, 6, 1, 0, 0).to_unix, now).should eq("Dec 6 01:00")
    Hotdish::Web::Presenters::VmPage.next_when(Time.local(2026, 12, 9, 1, 0, 0).to_unix, now).should eq("Tonight at 01:00")
    Hotdish::Web::Presenters::VmPage.next_when(Time.local(2026, 12, 8, 20, 0, 0).to_unix, now).should eq("Tonight at 20:00")
    Hotdish::Web::Presenters::VmPage.next_when(Time.local(2026, 12, 8, 15, 0, 0).to_unix, now).should eq("Today at 15:00")
    Hotdish::Web::Presenters::VmPage.next_when(Time.local(2026, 12, 9, 9, 0, 0).to_unix, now).should eq("Tomorrow at 09:00")
    Hotdish::Web::Presenters::VmPage.next_when(Time.local(2026, 12, 11, 1, 0, 0).to_unix, now).should eq("Dec 11 at 01:00")
  end

  it "points rescue mode at the protect tab and puts the steps there" do
    vm = WebSpec.vm(status: "rescue")
    html = WebSpec.render_vm_show(page(vm, "overview", "rescue"))
    html.should contain(%(href="/vms/web01/protect#rescue"))
    html.should_not contain(">Power</button>")
  end

  it "offers start instead of the running controls when the VM is stopped" do
    html = WebSpec.render_vm_show(page(WebSpec.vm, "overview", "shut_off"))
    html.should contain(%(action="/vms/web01/start"))
    html.should_not contain(%(action="/vms/web01/stop"))
    html.should_not contain(%(action="/vms/web01/force-off"))
    html.should_not contain(%(action="/vms/web01/reboot"))
  end

  it "offers protection on when the VM is unprotected and enables stop" do
    html = WebSpec.render_vm_show(page(WebSpec.vm(locked: false), "protect"))
    html.should contain("data-submit-on-change")
    html.should contain(%(<input type="hidden" name="tab" value="protect">\n    <input type="hidden" name="protected" value="true">))
    html = WebSpec.render_vm_show(page(WebSpec.vm(locked: false), "overview"))
    html.should_not contain("protect-off-modal")
    html.should_not contain(%(type="submit" disabled>Stop))
  end

  it "shows provisioning progress through data-job-id" do
    pg = page(WebSpec.vm(status: "provisioning"), "overview", "provisioning")
    pg.active_job = WebSpec.job(log: "#{XSS}\n")
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(data-job-id="7"))
    html.should contain("data-job-log")
    html.should contain(%(<span class="dot bg-warning"></span>Setting up))
    html.should_not contain("data-job-progress")
    clean(html)
  end

  it "shows the log and a clean up button when provisioning failed" do
    pg = page(WebSpec.vm(status: "failed"), "overview", "failed")
    pg.failed_job = WebSpec.job(status: "failed", log: "#{XSS}\n", error: "disk full")
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(action="/vms/web01/cleanup"))
    html.should contain("Clean up")
    html.should contain("Disk full.")
    clean(html)
  end

  it "renders the charts tab with ranges and series" do
    pg = page(WebSpec.vm, "charts")
    pg.range = "24h"
    pg.charts = [Hotdish::Web::Presenters::ChartSpec.new("CPU", "percent", %([{"url":"/api/v1/metrics?x=1","label":"CPU","metric":"cpu"}]))]
    html = WebSpec.render_vm_show(pg)
    html.should contain("data-vm-charts")
    html.should contain(%(data-range="24h"))
    html.should contain(%(name="range" value="24h" aria-pressed="true" data-chart-range="24h"))
    html.should contain(%(name="range" value="6h" aria-pressed="false" data-chart-range="6h"))
    html.should contain("&quot;metric&quot;:&quot;cpu&quot;")
    html.should contain(%(name="range" value="90d" data-chart-range="90d">Last 90 days</button>))
    html.should contain(%(name="range" value="5m" data-chart-range="5m">Last 5 minutes</button>))
    html.should contain(%(name="range" value="custom" aria-pressed="false" data-chart-range="custom">Custom</button>))
    html.should contain(%(action="/vms/web01/monitoring"))
    html.should contain("data-chart-period-form")
    html.should contain(%(type="datetime-local" id="chart_from"))
    html.should contain(%(type="datetime-local" id="chart_to"))
    html.should contain(">Apply</button>")
    html.should contain(">Reset zoom</button>")
    html.should contain("Drag across a chart to zoom in, double-click to zoom out.")
    html.should_not contain("data-from=")
    html.should_not contain(%(name="from"))
    html.should contain(%(class="small text-danger mb-2 d-none"))
    html.should contain("data-chart-totals")
  end

  it "hands the chart its size so the totals can show real amounts" do
    pg = page(WebSpec.vm, "charts")
    pg.charts = [Hotdish::Web::Presenters::ChartSpec.new("CPU usage", "percent", "[]", capacity: 2.0, capacity_unit: "vCPU"), Hotdish::Web::Presenters::ChartSpec.new("Disk", "bytes_per_second", "[]")]
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(data-capacity="2.0" data-capacity-unit="vCPU"))
    html.scan("data-capacity=").size.should eq(1)
    html.scan("data-chart-totals").size.should eq(2)
  end

  it "renders a custom chart range with hidden fields and its error" do
    pg = page(WebSpec.vm, "charts")
    pg.range = "custom"
    pg.range_from = 1_800_000_000_i64
    pg.range_to = 1_800_003_600_i64
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(name="range" value="custom" aria-pressed="true" data-chart-range="custom"))
    html.should contain(%(data-range="custom" data-from="1800000000" data-to="1800003600"))
    html.should contain(%(<input type="hidden" name="from" value="1800000000">))
    html.should contain(%(<input type="hidden" name="to" value="1800003600">))
    errored = page(WebSpec.vm, "charts")
    errored.range_error = "History only goes back 90 days."
    error_html = WebSpec.render_vm_show(errored)
    error_html.should contain(%(<p class="small text-danger mb-2" role="alert" data-chart-period-error>History only goes back 90 days.</p>))
    error_html.should contain(%(name="range" value="1h" aria-pressed="true" data-chart-range="1h"))
  end

  it "renders bandwidth below the charts on the monitoring tab" do
    pg = page(WebSpec.vm, "charts")
    pg.range = "6h"
    totals = Hotdish::Monitoring::Bandwidth::Totals
    pg.bandwidth = Hotdish::Web::Presenters::BandwidthView.new(
      today: totals.new(1024.0 * 1024 * 1024, 0.0),
      this_month: totals.new(5.0 * 1024 * 1024 * 1024, 2.0 * 1024 * 1024 * 1024),
      last_month: totals.zero,
      month: "2026-12",
      month_label: "December 2026",
      month_total: totals.new(5.0 * 1024 * 1024 * 1024, 2.0 * 1024 * 1024 * 1024),
      months: [{"2026-12", "December 2026"}, {"2026-11", "November 2026"}],
      days_json: "[[1,10.0,5.0]]",
      usage: [] of Hotdish::Web::Presenters::BandwidthUsage
    )
    html = WebSpec.render_vm_show(pg)
    html.should contain("This month")
    html.should contain("5 GB")
    html.should contain("Daily traffic, December 2026")
    html.should contain(%(<option value="2026-11">November 2026</option>))
    html.should contain("data-bandwidth-chart")
    html.should contain(%(<section id="bandwidth">))
    html.should contain(%(<h2 class="h5 mb-3">Bandwidth</h2>))
    html.should contain(%(action="/vms/web01/monitoring#bandwidth"))
    html.should contain(%(<input type="hidden" name="range" value="6h">))
    html.should_not contain(%(value="bandwidth"))
    html.should_not contain("/vms/web01/bandwidth")
    html.index("data-vm-charts").not_nil!.should be < html.index(%(id="bandwidth")).not_nil!
  end

  it "renders the console tab with links and escaped output" do
    pg = page(WebSpec.vm, "console")
    pg.console_text = XSS
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(href="/vms/web01/terminal"))
    html.should contain(%(href="/vms/web01/vnc"))
    html.should contain(%(data-console="web01"))
    clean(html)
  end

  it "renders the run command form on the setup section with the no-js fields" do
    html = WebSpec.render_vm_show(setup_page(WebSpec.vm))
    html.should contain(%(action="/vms/web01/run"))
    html.should contain(%(name="section" value="setup"))
    html.should contain("as root")
    html.should contain("audit log")
    html.should contain("16 KB")
    html.should contain("data-run-stdout")
  end

  it "lists saved scripts with checkboxes on the setup section" do
    pg = setup_page(WebSpec.vm)
    pg.saved_scripts = [
      Hotdish::VMs::Script.new(1_i64, "Guest baseline", "echo", true, 0_i64, 0_i64),
      Hotdish::VMs::Script.new(2_i64, XSS, "echo", false, 0_i64, 0_i64),
    ]
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(action="/vms/web01/run-scripts"))
    html.should contain(%(name="script_ids[]" value="1"))
    html.should contain(%(name="script_ids[]" value="2"))
    html.should contain("Run saved scripts")
    html.should contain("in the order listed here")
    clean(html)
  end

  it "hides the run result until there is one" do
    html = WebSpec.render_vm_show(setup_page(WebSpec.vm))
    html.should match(/class="d-none" data-run-result/)
  end

  it "renders the protect tab as restore points with row actions" do
    pg = page(WebSpec.vm, "protect")
    running = Hotdish::Web::Presenters::BackupsPresenter::Item.new(nil, WebSpec.job(kind: "backup", percent: 40.0))
    failed = Hotdish::Web::Presenters::BackupsPresenter::Item.new(backup(2_i64, "scheduled", "failed", nil, XSS), nil)
    full = Hotdish::Web::Presenters::BackupsPresenter::ChainInfo.new(true, 0, 1_048_576_i64, 0, false, nil)
    pg.backups_tab = backups_tab(pg.vm, [running, Hotdish::Web::Presenters::BackupsPresenter::Item.new(backup, nil, full), failed])
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(<h2 class="h5 mb-0">Restore points</h2>))
    html.should contain("Snapshots live on local and roll back in seconds.")
    html.should contain(%(action="/backups/vms/web01/backup"))
    html.should contain(%(<button class="btn btn-outline-secondary text-nowrap" type="submit" disabled>Back up now</button>))
    html.should contain(%(data-backups-job="7"))
    html.should contain(%(style="width: 40.0%"))
    html.should contain(%(title="#{WebSpec.timestamp(1_700_000_000_i64)}"))
    html.should contain("Full copy, 1 MB")
    html.should contain(%(Full copy, 1 MB <span class="text-body-secondary">taken by hand, ))
    html.should contain(%(data-restore-open data-restore-id="1" data-restore-action="/backups/1/restore"))
    html.should_not contain(%(data-restore-id="2" data-restore-action))
    html.should contain(%(id="restore_mode_in_place" value="in_place" autocomplete="off" data-restore-mode disabled>))
    html.should contain("Turn off protection first.")
    html.should_not contain(%(id="restore-in-place-modal"))
    html.should_not contain(%(id="restore-new-modal"))
    html.should contain(%(href="/backups/1/manifest"))
    html.should_not contain(%(href="/backups/2/manifest"))
    html.should contain(%(data-backup-action="/backups/1/delete"))
    html.should contain(%(value="web01-restored"))
    html.should contain(%(<select class="form-select" id="restore_host" name="host_id" data-host-select data-restore-host>))
    html.should contain(%(<option value="1" selected>local, same as now</option>))
    html.should contain(%(<option value="2">rack</option>))
    html.should contain(%(id="restore_ip_auto" value="auto"))
    html.should contain(%(<span class="font-monospace text-body-secondary" data-ip-next>10.0.0.21</span>))
    html.should contain(%(<option value="10.0.0.21" data-host-id="1">10.0.0.21 (10.0.0.0/24)</option>))
    html.should contain(%(<option value="10.2.0.5" data-host-id="2">10.2.0.5 (10.2.0.0/24, VLAN 30)</option>))
    html.should contain(%(data-restore-submit>Restore as web01-restored))
    html.should contain("Every day at 03:00.")
    html.should contain("Keeps the newest backup, plus the newest from each of the last 7 days and 4 weeks that have one.")
    html.should contain("No space limit.")
    html.should contain(%(<span class="badge bg-body-secondary text-body-secondary border">Uses defaults</span>))
    html.should_not contain("Go back to defaults")
    html.should contain(%(<a class="ms-2 small" href="#schedule" data-schedule-open>Edit</a>))
    html.should contain(%(<section class="border-top mt-5 pt-3" id="schedule">))
    html.should contain(%(data-bs-target="#schedule-form"))
    html.should contain(%(<div class="collapse" id="schedule-form">))
    html.should contain(%(<form method="post" action="/backups/vms/web01/schedule" data-schedule-form>))
    html.should contain(%(id="schedule_retention_defaults" value="defaults" data-schedule-mode checked))
    html.should contain(%(name="keep_monthly"))
    html.should contain(%(name="drill_interval_days"))
    html.should contain(%(<h3 class="h6 mb-0">Restore drills</h3>))
    html.should contain(%(action="/backups/vms/web01/drill"))
    html.should contain(%(data-protect-switch))
    html.should contain(%(id="modal_protect_off"))
    html.should_not contain("Schedules and what they keep")
    clean(html)
  end

  it "marks custom schedule parts and offers to go back to the defaults" do
    pg = page(WebSpec.vm, "protect")
    tab = backups_tab(pg.vm)
    schedule = tab.schedule.copy_with(frequency: "weekly", weekday: 2, keep_monthly: 6, max_age_days: 400, max_size_gb: 100, custom_timing: true, custom_retention: true, custom_size: true)
    pg.backups_tab = tab.copy_with(schedule: schedule, stored_bytes: 12_i64 * Hotdish::Backups::GIB)
    html = WebSpec.render_vm_show(pg)
    html.should contain("Every Tuesday at 03:00.")
    html.should contain("Keeps the newest backup, plus the newest from each of the last 7 days, 4 weeks and 6 months that have one. Anything older than 400 days is deleted, except the newest.")
    html.should contain("Capped at 100 GB across all destinations. Using 12 GB now.")
    html.scan(%(<span class="badge bg-primary-subtle text-primary-emphasis border border-primary-subtle">Custom</span>)).size.should eq(3)
    html.scan(%(<span class="badge bg-body-secondary text-body-secondary border">Uses defaults</span>)).size.should eq(2)
    html.should contain(%(action="/backups/vms/web01/schedule/defaults"))
    html.should contain(%(<input type="hidden" name="return" value="/vms/web01/protect#schedule">))
    html.should contain(%(id="schedule_timing_custom" value="custom" data-schedule-mode checked))
    html.should contain("Go back to defaults")
  end

  it "shows an empty protect tab with the create button in the header" do
    html = WebSpec.render_vm_show(page(WebSpec.vm, "protect"))
    html.should contain(%(<p class="text-body-secondary" data-restore-none="all">Nothing to restore from yet.))
    html.should contain(%(<form method="post" action="/backups/vms/web01/backup">))
    html.should_not contain("data-restore-open")
    html.should_not contain("data-restore-panel")
  end

  it "says what is missing for backups instead of offering a button that fails" do
    pg = page(WebSpec.vm, "protect")
    pg.backups_tab = backups_tab(pg.vm, [Hotdish::Web::Presenters::BackupsPresenter::Item.new(backup, nil)], s3: false, key: false)
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(href="/system/integrations/s3"))
    html.should contain("Add a backup destination to get started.")
    html.should contain(%(href="/system/integrations/destinations"))
    html.should contain(%(href="/backups/key"))
    html.should contain("the backup key is missing")
    html.should contain(%(<button class="btn btn-outline-secondary text-nowrap" type="submit" disabled>Back up now</button>))
    html.should contain(%(<button class="btn btn-sm btn-outline-secondary" type="button" disabled>Restore</button>))
    html.should_not contain("data-restore-open")
    html.should contain("Restores can't run until a destination and the backup key are set up.")
  end

  it "explains restoring over the vm and asks for its name when unprotected" do
    pg = page(WebSpec.vm(locked: false), "protect")
    pg.backups_tab = backups_tab(pg.vm, [Hotdish::Web::Presenters::BackupsPresenter::Item.new(backup, nil)], address: nil)
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(id="restore_mode_in_place" value="in_place" autocomplete="off" data-restore-mode>))
    html.should contain(%(data-confirm-name="web01"))
    html.should contain(%(Type <span class="fw-medium">web01</span> to restore over it))
    html.should contain(%(name="typed_name"))
    html.should contain("shuts down for the swap and its snapshots are deleted")
    html.should contain("There are no free IPv4 addresses.")
    html.should contain(%(id="restore_ip_pick" value="pick" autocomplete="off" data-ip-mode disabled>))
    html.should contain(%(data-restore-can-new="0"))
    html.should contain(%(data-restore-submit disabled>Restore as web01-restored))
  end

  it "says when no host is online and taking new VMs to restore to" do
    pg = page(WebSpec.vm, "protect")
    pg.backups_tab = backups_tab(pg.vm, [Hotdish::Web::Presenters::BackupsPresenter::Item.new(backup, nil)], hosts: [] of Hotdish::Web::Presenters::BackupsPresenter::HostChoice)
    html = WebSpec.render_vm_show(pg)
    html.should contain("No host is online and taking new VMs, so there's nowhere to restore to.")
    html.should_not contain(%(name="host_id"))
    html.should contain(%(data-restore-submit disabled>Restore as web01-restored))
  end

  it "renders the settings tab with resize, keys and a disabled delete while protected" do
    pg = page(WebSpec.vm, "settings")
    pg.section = "resources"
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(action="/vms/web01/resize"))
    html.should_not contain("Save and restart")
    html.should contain(%(name="restart" value="false">Save))
    html.should_not contain(%(action="/vms/web01/ip"))
    html.should_not contain(%(action="/vms/web01/ssh-keys/1/push"))
    html.should_not contain(%(type="button" disabled>Delete web01))
  end

  it "splits the settings tab into sections with their own links" do
    html = WebSpec.render_vm_show(page(WebSpec.vm, "settings"))
    html.should contain(%(<a class="nav-link active" href="/vms/web01/settings" aria-current="page">Details</a>))
    html.should contain(%(href="/vms/web01/settings/resources">Resources</a>))
    html.should contain(%(<section id="details">))
    html.should contain(%(<dt class="col-sm-4 fw-normal text-body-secondary">Login user</dt>))
    html.should contain(%(<h3 class="h6 mt-4 mb-2" id="notes"><label for="vm_notes">Notes</label></h3>))
    html.should contain(%(action="/vms/web01/notes"))
    html.should contain(%(<input type="hidden" name="section" value="details">))
    html.should contain(%(href="/vms/web01/settings/access">Access</a>))
    html.should contain(%(href="/vms/web01/settings/setup">VM setup</a>))
    html.should contain(%(href="/vms/web01/settings/manage">Move, reinstall, delete</a>))
  end

  it "renders the keys and password on the access section" do
    pg = page(WebSpec.vm, "settings")
    pg.section = "access"
    pg.ssh_keys = [WebSpec.key]
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(<a class="nav-link active" href="/vms/web01/settings/access" aria-current="page">Access</a>))
    html.should contain(%(action="/vms/web01/ssh-keys/1/push"))
    html.should contain(%(action="/vms/web01/ssh-keys/1/revoke"))
    html.should contain(%(action="/vms/web01/password"))
    html.should_not contain(%(action="/vms/web01/resize"))
  end

  it "renders a disabled delete on the manage section while protected" do
    pg = page(WebSpec.vm, "settings")
    pg.section = "manage"
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(type="button" disabled>Delete web01))
    html.should_not contain(%(action="/vms/web01/delete"))
    html.should_not contain(%(action="/vms/web01/resize"))
  end

  it "puts one export menu on the page with an entry for every chart" do
    pg = page(WebSpec.vm, "charts")
    pg.charts = [Hotdish::Web::Presenters::ChartSpec.new("CPU usage", "percent", "[]"), Hotdish::Web::Presenters::ChartSpec.new("Memory usage", "percent", "[]")]
    html = WebSpec.render_vm_show(pg)
    html.scan("data-chart-export-all>").size.should eq(1)
    html.should contain(%(data-chart-export="CPU usage">CPU usage as CSV</button>))
    html.should contain(%(data-chart-export="Memory usage">Memory usage as CSV</button>))
  end

  it "has a network tab" do
    html = WebSpec.render_vm_show(page(WebSpec.vm, "overview"))
    html.should contain(%(href="/vms/web01/network"))
  end

  it "lists every address with a remove button for extras, an add form and private networks on the network tab" do
    pg = page(WebSpec.vm, "network")
    main = Hotdish::VMs::IpPool::Address.new(1_i64, 1_i64, "10.0.0.5", "used", 1_i64, 24, "10.0.0.1", ["1.1.1.1"], false, nil, true)
    extra = Hotdish::VMs::IpPool::Address.new(2_i64, 1_i64, "10.0.0.6", "used", 1_i64, 24, "10.0.0.1", ["1.1.1.1"], false, nil, false)
    pg.addresses = [main, extra]
    pg.free_addresses = [Hotdish::Web::Presenters::FreeAddress.new("10.0.0.20", 1_i64, "10.0.0.0/24")]
    pg.private_networks = [Hotdish::Web::Presenters::PrivateMembership.new(3_i64, "backend", "10.99.0.2", "hdpriv3", [Hotdish::Web::Presenters::PrivatePeer.new("db01", "10.99.0.3")])]
    html = WebSpec.render_vm_show(pg)
    html.should contain("10.0.0.6")
    html.should contain(%(action="/vms/web01/ips/remove"))
    html.should contain(%(name="address" value="10.0.0.6"))
    html.should_not contain(%(name="address" value="10.0.0.5"))
    html.should contain(%(action="/vms/web01/ips"))
    html.should contain(%(action="/vms/web01/ip"))
    html.should contain(%(name="tab" value="network"))
    html.should contain(%(href="/network/private/3"))
    html.should contain("10.99.0.2")
    html.should contain("hdpriv3")
    html.should contain(%(action="/vms/web01/private-networks/3/remove"))
    html.should contain(%(data-bs-target="#modal_leave_private_3"))
    html.should contain(%(db01 at <span class="font-monospace">10.99.0.3</span>))
    html.should contain("web01 loses the address")
  end

  it "says when a VM is on a private network alone and when it is on none" do
    pg = page(WebSpec.vm, "network")
    pg.host_name = "pv1"
    WebSpec.render_vm_show(pg).should contain("Not on any private network yet.")
    pg.private_networks = [Hotdish::Web::Presenters::PrivateMembership.new(3_i64, "backend", "10.99.0.2", "hdpriv3")]
    WebSpec.render_vm_show(pg).should contain("No other VMs yet")
  end

  it "offers the private networks a running VM can join" do
    pg = page(WebSpec.vm, "network")
    pg.state = "running"
    pg.host_name = "pv1"
    pg.private_choices = [Hotdish::Web::Presenters::PrivateChoice.new(4_i64, "data", 1_i64, "10.200.4.0/24")]
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(action="/vms/web01/private-networks"))
    html.should contain(%(<option value="4">data</option>))
    html.should contain("nothing to configure")
  end

  it "asks to start a stopped VM before it joins a private network" do
    pg = page(WebSpec.vm, "network")
    pg.state = "shut_off"
    pg.private_choices = [Hotdish::Web::Presenters::PrivateChoice.new(4_i64, "data", 1_i64, "10.200.4.0/24")]
    html = WebSpec.render_vm_show(pg)
    html.should_not contain(%(action="/vms/web01/private-networks"))
    html.should contain("Start web01 first")
    html.should contain("so it has to be running")
  end

  it "points out the VLAN and labels pool addresses with it" do
    pg = page(WebSpec.vm, "network")
    main = Hotdish::VMs::IpPool::Address.new(1_i64, 1_i64, "10.0.0.5", "used", 1_i64, 24, "10.0.0.1", ["1.1.1.1"], false, nil, true, 120)
    pg.addresses = [main]
    pg.vlan = 120
    pg.free_addresses = [Hotdish::Web::Presenters::FreeAddress.new("10.0.0.20", 1_i64, "10.0.0.0/24", 120)]
    html = WebSpec.render_vm_show(pg)
    html.should contain("on VLAN 120")
    html.should contain("10.0.0.20 (10.0.0.0/24, VLAN 120)")
  end

  it "renders the delete modal when unprotected" do
    pg = page(WebSpec.vm(locked: false), "settings")
    pg.section = "manage"
    html = WebSpec.render_vm_show(pg)
    html.should contain(%(action="/vms/web01/delete"))
    html.should contain(%(data-confirm-name="web01"))
    html.should contain(%(name="confirm_name"))
  end

  it "points to the VNC console when the agent is dead" do
    pg = page(WebSpec.vm, "settings")
    pg.error = "The guest agent isn't answering."
    pg.agent_dead = true
    html = WebSpec.render_vm_show(pg)
    html.should contain("The guest agent isn&#39;t answering.")
    html.should contain(%(href="/vms/web01/vnc"))
  end

  it "puts a csrf field in every post form" do
    [{"overview", "resources"}, {"run", "resources"}, {"protect", "resources"}, {"settings", "resources"}, {"settings", "access"}, {"settings", "setup"}, {"settings", "manage"}].each do |(tab, section)|
      pg = page(WebSpec.vm(locked: false), tab)
      pg.section = section
      pg.ssh_keys = [WebSpec.key]
      html = WebSpec.render_vm_show(pg)
      html.scan(/<form [^>]*method="post"/).size.should eq(html.scan(/name="_csrf"/).size)
    end
  end
end

describe "dashboard" do
  it "renders room on each host, the busiest VMs and the activity list with live hooks" do
    vm = WebSpec.vm
    stats = WebSpec.domain_stats
    gib = 1024_i64 * 1024 * 1024
    cap = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1000_i64 * gib, 800_i64 * gib, 300_i64 * gib, 16384_i64, 8192_i64, 8, 6, 100_i64 * gib)
    room = Hotdish::Web::Presenters::CapacityPresenter.build(1_i64, cap, 1_700_000_000_i64, WebSpec.host_stats, Hotdish::VMs::Capacity::Pending.new(0, 0_i64, 0_i64), 9, true, Hotdish::Web::Presenters::CapacityPresenter.preset)
    html = WebSpec.render_dashboard([WebSpec.host(stats: WebSpec.host_stats)], [WebSpec.row(vm, stats: stats)], recent: [WebSpec.job(7_i64, "failed")], rooms: {1_i64 => room})
    html.should contain(%(<tr data-host="1">))
    html.should contain(%(<th class="text-body-secondary">vCPUs free</th>))
    html.should contain(%(data-host-room="cpu"><span class="fw-medium">26</span> <span class="text-body-secondary">of 32</span>))
    html.should contain(%(data-host-room="ram"><span class="fw-medium">6 GB</span> <span class="text-body-secondary">of 14 GB</span>))
    html.should_not contain("progress")
    html.should contain("1 Medium<div class=\"small text-body-secondary\">2 vCPU, 4 GB, 40 GB</div>")
    html.should contain(%(data-live="vm:web01|net_tx_bps|rate"))
    html.should contain(%(<th class="text-end d-none d-md-table-cell text-body-secondary">Network out</th>))
    html.should contain(%(<span class="font-monospace text-body-secondary flex-shrink-0">))
    html.should contain(%(<div class="small text-break text-danger-emphasis">Failed))
    html.should contain(%(data-live="vm:web01|cpu_percent|percent"))
    html.should contain(%(data-vm-row="web01"))
    html.should contain("13%")
    html.should contain(%(href="/jobs/7">Creating VM</a>))
    html.should contain("All quiet")
    html.should_not contain("Active alerts")
  end

  it "says when a host has no room, isn't taking VMs or hasn't been checked yet" do
    gib = 1024_i64 * 1024 * 1024
    full = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1000_i64 * gib, 800_i64 * gib, 0_i64, 16384_i64, 14336_i64, 8, 0, 100_i64 * gib)
    none = Hotdish::VMs::Capacity::Pending.new(0, 0_i64, 0_i64)
    medium = Hotdish::Web::Presenters::CapacityPresenter.preset
    rooms = {1_i64 => Hotdish::Web::Presenters::CapacityPresenter.build(1_i64, full, 0_i64, nil, none, 9, true, medium)}
    html = WebSpec.render_dashboard([WebSpec.host, WebSpec.host("pv2", id: 2_i64)], [] of Hotdish::Web::Presenters::VmRow, rooms: rooms)
    html.should contain("None")
    html.should contain("Out of memory")
    html.should contain("Not read yet")
    closed = {1_i64 => Hotdish::Web::Presenters::CapacityPresenter.build(1_i64, full, 0_i64, nil, none, 9, false, medium)}
    WebSpec.render_dashboard([WebSpec.host.copy_with(accepts_new_vms: false)], [] of Hotdish::Web::Presenters::VmRow, rooms: closed).should contain(">Paused</td>")
  end

  it "falls back to a smaller size when a Medium won't fit, and warns when storage is nearly full" do
    gib = 1024_i64 * 1024 * 1024
    none = Hotdish::VMs::Capacity::Pending.new(0, 0_i64, 0_i64)
    tight = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1000_i64 * gib, 100_i64 * gib, 0_i64, 16384_i64, 12288_i64, 8, 0, 100_i64 * gib)
    room = Hotdish::Web::Presenters::CapacityPresenter.build(1_i64, tight, 0_i64, nil, none, 9, true, Hotdish::Web::Presenters::CapacityPresenter.preset)
    room.fits.should eq(0)
    fit = Hotdish::Web::Presenters::CapacityPresenter.fit(room, Hotdish::Web::Presenters::CapacityPresenter.preset).not_nil!
    fit.preset.label.should eq("Small")
    fit.count.should eq(1)
    html = WebSpec.render_dashboard([WebSpec.host], [] of Hotdish::Web::Presenters::VmRow, rooms: {1_i64 => room})
    html.should contain("1 Small")
    html.should contain(%(<div class="small text-warning-emphasis">Disk is 90% full</div>))
  end

  it "puts the busiest VMs first" do
    quiet = WebSpec.row(WebSpec.vm(name: "quiet"), stats: WebSpec.domain_stats("quiet").copy_with(cpu_percent: 1.0))
    busy = WebSpec.row(WebSpec.vm(name: "busy"), stats: WebSpec.domain_stats("busy").copy_with(cpu_percent: 80.0))
    idle = WebSpec.row(WebSpec.vm(name: "idle"))
    Hotdish::Web::Presenters::DashboardPresenter.busiest([quiet, idle, busy]).map(&.vm.name).should eq(["busy", "quiet", "idle"])
  end

  it "labels activity days" do
    today = Time.local(2026, 12, 8, 10, 0, 0)
    Hotdish::Web::Presenters::DashboardPresenter.day_label("2026-12-08", today).should eq("Today")
    Hotdish::Web::Presenters::DashboardPresenter.day_label("2026-12-07", today).should eq("Yesterday")
    Hotdish::Web::Presenters::DashboardPresenter.day_label("2026-12-01", today).should eq("Dec 1")
  end

  it "lists what needs attention with one action each" do
    items = [
      Hotdish::Web::Presenters::DashboardPresenter::Attention.new("danger", "Backup of db01 failed", "It failed 6h ago.", "/jobs/4", "See the log"),
      Hotdish::Web::Presenters::DashboardPresenter::Attention.new("warning", "pv1 isn't hardened", "Review it.", "/hosts/2/security", "Review"),
    ]
    html = WebSpec.render_dashboard([WebSpec.host], [] of Hotdish::Web::Presenters::VmRow, items)
    html.should contain("Needs attention")
    html.should contain(%(<span class="dot bg-danger flex-shrink-0"></span>))
    html.should contain(%(<span class="dot bg-warning flex-shrink-0"></span>))
    html.should contain("Backup of db01 failed")
    html.should contain(%(href="/jobs/4">See the log</a>))
    html.should_not contain("All quiet")
  end

  it "renders without samples and escapes names and attention text" do
    items = [Hotdish::Web::Presenters::DashboardPresenter::Attention.new("danger", XSS, XSS, "/monitoring", "Open alerts")]
    html = WebSpec.render_dashboard([WebSpec.host(XSS)], [WebSpec.row(WebSpec.vm(name: XSS))], items)
    clean(html)
    html.should contain("No stats yet")
  end
end

describe "jobs" do
  it "lists jobs" do
    html = WebSpec.render_jobs_index([WebSpec.job, WebSpec.job(8_i64, "failed", vm_name: nil)])
    html.should contain(%(href="/jobs/7"))
    html.should contain("Creating VM")
  end

  it "shows a running job with cancel and live hooks" do
    html = WebSpec.render_job_show(WebSpec.job(log: "#{XSS}\n"))
    html.should contain(%(action="/jobs/7/cancel"))
    html.should contain(%(data-job-id="7"))
    html.should contain("data-job-log")
    clean(html)
  end

  it "hides cancel once a job has finished and shows the error" do
    html = WebSpec.render_job_show(WebSpec.job(status: "failed", error: XSS))
    html.should_not contain("/cancel")
    clean(html)
  end
end

describe "scripts" do
  it "lists scripts and marks the built in one" do
    scripts = Hotdish::VMs::Scripts.all
    html = WebSpec.render_scripts_index(scripts)
    html.should contain("Guest baseline")
    html.should contain("Built-in")
    html.should contain(%(href="/scripts/new"))
  end

  it "renders the form with a monospace textarea and no delete for the baseline" do
    baseline = Hotdish::VMs::Scripts.baseline
    html = WebSpec.render_script_form(baseline, baseline.name, baseline.body)
    html.should contain("font-monospace")
    html.should contain("readonly")
    html.should_not contain("/delete")
  end

  it "offers delete for a saved script and escapes the body" do
    script = Hotdish::VMs::Scripts.create("rails", XSS, Hotdish::Audit::Actor.system)
    html = WebSpec.render_script_form(script, script.name, script.body)
    html.should contain(%(action="/scripts/#{script.id}/delete"))
    clean(html)
  end

  it "renders a new form with an error" do
    html = WebSpec.render_script_form(nil, "", "", "The script is empty.")
    html.should contain("The script is empty.")
    html.should contain(%(action="/scripts"))
  end
end

describe "network" do
  it "renders subnets, addresses and the add form" do
    actor = Hotdish::Audit::Actor.system
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/29", "10.0.0.1", ["1.1.1.1"], [] of String, actor)
    Hotdish::VMs::IpPool.reserve(1_i64, 1_i64) rescue nil
    networks = Hotdish::Web::Presenters::NetworkPresenter.networks
    html = WebSpec.render_network(networks, {1_i64 => XSS})
    html.should contain("10.0.0.0/29")
    html.should contain("free")
    html.should contain(%(action="/system/network/subnets"))
    html.should contain(%(action="/system/network/subnets/))
    html.should contain("10.0.0.2")
  end

  it "escapes form values and errors" do
    html = WebSpec.render_network([] of Hotdish::Web::Presenters::HostNetwork, {} of Int64 => String, Hotdish::Web::Forms::SubnetForm.new(nil, XSS, "", "", "", XSS), XSS)
    clean(html)
    html = WebSpec.render_network([] of Hotdish::Web::Presenters::HostNetwork, {} of Int64 => String, addr_form: Hotdish::Web::Forms::HostIpForm.new(XSS, XSS, XSS, true, XSS, XSS), addr_error: XSS)
    clean(html)
  end

  it "adds IP addresses for any host from the Network page, with the host picked from the link" do
    Hotdish::VMs::IpPool.add_addresses(1_i64, "203.0.113.10-11", "203.0.113.1", ["1.1.1.1"], {} of String => String, Hotdish::Audit::Actor.system)
    networks = Hotdish::Web::Presenters::NetworkPresenter.networks
    html = WebSpec.render_network(networks, {} of Int64 => String, picked_host: 1_i64)
    html.should contain(%(action="/system/network/addresses"))
    html.should contain(%(id="addresses_host" name="host_id"))
    html.should contain(%(<option value="1" selected>))
    html.should contain(%(<div class="collapse mb-5 show" id="add_addresses">))
    html.should contain("This provider gives each IP its own MAC address")
    html.should match(%r{action="/hosts/1/ips/\d+/remove"})
    html.should contain(%(<input type="hidden" name="back" value="/system/network">))
    html.should contain(%(action="/system/network/subnets"))
    html.should_not contain("add them on the host")
    WebSpec.render_network(networks, {} of Int64 => String).should_not contain(%(<div class="collapse mb-5 show" id="add_addresses">))
  end

  it "shows the VLAN of a subnet and offers the field" do
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/29", "10.0.0.1", ["1.1.1.1"], [] of String, Hotdish::Audit::Actor.system, 120)
    html = WebSpec.render_network(Hotdish::Web::Presenters::NetworkPresenter.networks, {} of Int64 => String)
    html.should contain("VLAN 120")
    html.should contain(%(name="vlan"))
    html.should contain("Leave this empty unless your provider gave you a VLAN ID.")
  end
end

describe "drift" do
  it "points unknown domains at the bring in page and renders orphans, mismatches and missing domains" do
    domain = Hotdish::HostTypes::DomainInfo.new(XSS, "u", Hotdish::HostTypes::DomainState::Running, 2, 2_097_152_i64, 2_097_152_i64, true, true)
    report = Hotdish::VMs::Drift::Report.new(1_i64, [domain], [Hotdish::VMs::Drift::OrphanIp.new("10.0.0.7", "used", "10.0.0.0/24")], [Hotdish::VMs::Drift::IpMismatch.new("web01", "10.0.0.5", ["10.0.0.6"])], ["gone01"])
    html = WebSpec.render_drift([Hotdish::Web::Presenters::HostDrift.new(WebSpec.host, report, 1_699_999_900_i64, nil)])
    html.should contain(%(href="/hosts/1/bring-in"))
    html.should_not contain("/system/drift/adopt")
    html.should contain("10.0.0.7")
    html.should contain("10.0.0.6")
    html.should contain("gone01")
    clean(html)
  end

  it "says nothing drifted and shows host problems" do
    empty = Hotdish::VMs::Drift::Report.new(1_i64, [] of Hotdish::HostTypes::DomainInfo, [] of Hotdish::VMs::Drift::OrphanIp, [] of Hotdish::VMs::Drift::IpMismatch, [] of String)
    html = WebSpec.render_drift([Hotdish::Web::Presenters::HostDrift.new(WebSpec.host, empty, 1_699_999_900_i64, nil), Hotdish::Web::Presenters::HostDrift.new(WebSpec.host("pv1", "remote", id: 2_i64), nil, nil, "pv1 isn't connected right now.")])
    html.should contain("Nothing has drifted")
    html.should contain(%(action="/system/drift/refresh"))
    html.should contain("pv1 isn&#39;t connected right now.")
  end
end

describe "error pages" do
  it "renders inside the layout when signed in" do
    env = WebSpec.env
    html = Hotdish::Web::ErrorPages.render_for(env, "Page not found", "It may have been removed, or the link is old.", "/", "Go to the dashboard", "not found")
    html.should contain("<h1 class=\"h5\">Page not found</h1>")
    html.should contain("csrf-token")
    html.should contain(%(href="/system/integrations"))
    env.response.headers["Content-Type"].should eq("text/html")
  end

  it "uses the bare page when signed out" do
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/nope"), HTTP::Server::Response.new(IO::Memory.new))
    html = Hotdish::Web::ErrorPages.render_for(env, "Page not found", "It may have been removed, or the link is old.", "/", "Go to the dashboard", "not found")
    html.should contain("Page not found")
    html.should_not contain("csrf-token")
    html.should_not contain("sidebar")
  end

  it "keeps api and agent paths plain" do
    env = HTTP::Server::Context.new(HTTP::Request.new("GET", "/api/v1/nope"), HTTP::Server::Response.new(IO::Memory.new))
    Hotdish::Web::ErrorPages.render_for(env, "Page not found", "x", "/", "Go", "not found").should eq("not found")
    env.response.headers["Content-Type"].should eq("text/plain")
  end
end
