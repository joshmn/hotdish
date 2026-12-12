require "./support/http"

private NOW       = Time.utc(2026, 12, 8, 12, 0, 0).to_unix
private NO_LABELS = {} of Int64 => String

private def list_vm(name : String, id : Int64, vcpus : Int32 = 2, ram_mb : Int64 = 4096_i64, disk_gb : Int64 = 40_i64, host_id : Int64 = 1_i64, locked : Bool = false) : Hotdish::VMs::VM
  WebSpec.vm(name: name, id: id, locked: locked).copy_with(vcpus: vcpus, ram_mb: ram_mb, disk_gb: disk_gb, host_id: host_id)
end

private def list_row(vm : Hotdish::VMs::VM, state : String = "running", cpu : Float64? = nil, last : Int64? = nil, failed : Bool = false, host : String = "local", image : String = "ubuntu-24.04") : Hotdish::Web::Presenters::VmRow
  stats = cpu ? WebSpec.domain_stats(vm.name).copy_with(cpu_percent: cpu) : nil
  Hotdish::Web::Presenters::VmRow.new(vm, host, image, state, stats, last, nil, failed)
end

private def names(rows : Array(Hotdish::Web::Presenters::VmRow)) : Array(String)
  rows.map(&.vm.name)
end

private def params(query : String) : Hotdish::Web::Presenters::VmList::Params
  Hotdish::Web::Presenters::VmList::Params.from(HTTP::Params.parse(query))
end

private def fleet : Array(Hotdish::Web::Presenters::VmRow)
  [
    list_row(list_vm("web-01", 1_i64, 2, 4096_i64, 80_i64), cpu: 41.0, last: NOW - 6 * 3600, host: "pv-01"),
    list_row(list_vm("db-01", 2_i64, 4, 16384_i64, 200_i64), cpu: 33.0, failed: true, last: NOW - 7 * 3600, host: "pv-01", image: "debian-12"),
    list_row(list_vm("CI-runner", 3_i64, 8, 8192_i64, 120_i64), cpu: 94.0, last: NOW - 5 * 86_400, host: "pv-02"),
    list_row(list_vm("minecraft", 4_i64, 4, 8192_i64, 60_i64), cpu: 28.0, host: "pv-02", image: "debian-12"),
    list_row(list_vm("win-build", 5_i64, 4, 8192_i64, 120_i64), state: "shut_off", last: NOW - 86_400, host: "pv-03", image: "iso"),
    list_row(list_vm("ipv6-test", 6_i64, 1, 1024_i64, 20_i64), cpu: 2.0, last: NOW - 3600, host: "pv-03", image: "ubuntu-24.04"),
  ]
end

describe Hotdish::Web::Presenters::VmList do
  describe "params" do
    it "falls back to the defaults for anything it doesn't know" do
      list = params("sort=bogus&dir=sideways&backups=lots&view=everything&host=abc")
      list.sort.should eq("name")
      list.dir.should eq("asc")
      list.backups.should eq("")
      list.view.should eq("all")
      list.host.should be_nil
      list.filtered?.should be_false
      list.path.should eq("/vms")
    end

    it "keeps every filter and the sort in the path, leaving defaults out" do
      list = params("q=web&host=2&state=running&system=Debian%2012&backups=stale&view=running&sort=cpu&dir=desc")
      list.filtered?.should be_true
      list.path.should eq("/vms?q=web&host=2&state=running&system=Debian+12&backups=stale&view=running&sort=cpu&dir=desc")
      params("sort=name").path.should eq("/vms")
      params("sort=name&dir=desc").path.should eq("/vms?sort=name&dir=desc")
    end

    it "toggles the direction on the active column and starts new ones ascending" do
      list = params("q=web&sort=size")
      list.sort_path("size").should eq("/vms?q=web&sort=size&dir=desc")
      list.sort_path("cpu").should eq("/vms?q=web&sort=cpu&dir=asc")
      params("sort=size&dir=desc").sort_path("size").should eq("/vms?sort=size&dir=asc")
      params("q=web").sort_path("name").should eq("/vms?q=web&sort=name&dir=desc")
    end

    it "keeps the sort and filters when switching tabs" do
      params("q=web&backups=never&sort=host&dir=desc").tab_path("stopped").should eq("/vms?q=web&backups=never&view=stopped&sort=host&dir=desc")
      params("view=running&sort=host").tab_path("all").should eq("/vms?sort=host&dir=asc")
    end
  end

  describe "sorting" do
    it "sorts by name ignoring case, both ways" do
      names(described_sort("name", "asc")).should eq(["CI-runner", "db-01", "ipv6-test", "minecraft", "web-01", "win-build"])
      names(described_sort("name", "desc")).should eq(["win-build", "web-01", "minecraft", "ipv6-test", "db-01", "CI-runner"])
    end

    it "sorts by state label and breaks ties by name" do
      names(described_sort("state", "asc")).should eq(["CI-runner", "db-01", "ipv6-test", "minecraft", "web-01", "win-build"])
      names(described_sort("state", "desc")).should eq(["win-build", "CI-runner", "db-01", "ipv6-test", "minecraft", "web-01"])
    end

    it "sorts by host and then by name" do
      names(described_sort("host", "asc")).should eq(["db-01", "web-01", "CI-runner", "minecraft", "ipv6-test", "win-build"])
      names(described_sort("host", "desc")).should eq(["ipv6-test", "win-build", "CI-runner", "minecraft", "db-01", "web-01"])
    end

    it "sorts by vcpus, then memory, then disk" do
      names(described_sort("size", "asc")).should eq(["ipv6-test", "web-01", "minecraft", "win-build", "db-01", "CI-runner"])
      names(described_sort("size", "desc")).should eq(["CI-runner", "db-01", "win-build", "minecraft", "web-01", "ipv6-test"])
    end

    it "sorts by live cpu with VMs that have no reading last in both directions" do
      names(described_sort("cpu", "asc")).should eq(["ipv6-test", "minecraft", "db-01", "web-01", "CI-runner", "win-build"])
      names(described_sort("cpu", "desc")).should eq(["CI-runner", "web-01", "db-01", "minecraft", "ipv6-test", "win-build"])
    end

    it "ignores a stale reading on a VM that isn't running" do
      stopped = list_row(list_vm("old", 9_i64), state: "shut_off", cpu: 99.0)
      Hotdish::Web::Presenters::VmList.cpu(stopped).should be_nil
    end

    it "sorts by last backup with VMs that never had one last in both directions" do
      names(described_sort("last_backup", "asc")).should eq(["CI-runner", "win-build", "db-01", "web-01", "ipv6-test", "minecraft"])
      names(described_sort("last_backup", "desc")).should eq(["ipv6-test", "web-01", "db-01", "win-build", "CI-runner", "minecraft"])
    end
  end

  describe "filtering" do
    it "filters by host" do
      names(filtered("host=2")).should be_empty
      rows = fleet.map { |row| row.vm.name == "db-01" ? list_row(row.vm.copy_with(host_id: 2_i64)) : row }
      names(Hotdish::Web::Presenters::VmList.filter(rows, params("host=2"), NO_LABELS, NOW)).should eq(["db-01"])
      names(Hotdish::Web::Presenters::VmList.filter(rows, params("host=1&backups=never"), NO_LABELS, NOW)).should eq(["minecraft"])
    end

    it "filters by the system the VM runs" do
      names(filtered("system=Debian+12+%28bookworm%29")).should eq(["db-01", "minecraft"])
      names(filtered("system=Installed+from+an+ISO")).should eq(["win-build"])
      names(filtered("system=Nothing+like+it")).should be_empty
    end

    it "lists the systems actually in use, once each" do
      Hotdish::Web::Presenters::VmList.systems(fleet).should eq(["Debian 12 (bookworm)", "Installed from an ISO", "Ubuntu 24.04 LTS"])
    end

    it "filters by backup state" do
      names(filtered("backups=failed")).should eq(["db-01"])
      names(filtered("backups=never")).should eq(["minecraft"])
      names(filtered("backups=stale")).should eq(["CI-runner"])
      names(filtered("backups=")).size.should eq(6)
    end

    it "combines every filter with the view tab and the search" do
      names(filtered("view=running&system=Debian+12+%28bookworm%29")).should eq(["db-01", "minecraft"])
      names(filtered("view=running&system=Debian+12+%28bookworm%29&backups=failed")).should eq(["db-01"])
      names(filtered("view=attention&system=Debian+12+%28bookworm%29")).should eq(["db-01"])
      names(filtered("view=stopped&backups=stale")).should be_empty
      names(filtered("q=ci&backups=stale")).should eq(["CI-runner"])
      names(filtered("q=ci&backups=failed")).should be_empty
    end

    it "sorts what's left after filtering" do
      list = params("view=running&system=Ubuntu+24.04+LTS&sort=cpu&dir=desc")
      kept = Hotdish::Web::Presenters::VmList.sort(Hotdish::Web::Presenters::VmList.filter(fleet, list, NO_LABELS, NOW), list)
      names(kept).should eq(["CI-runner", "web-01", "ipv6-test"])
    end
  end

  describe "time in state" do
    it "says how long a VM has been running" do
      Hotdish::Web::Presenters::VmList.state_note("running", NOW - 41 * 86_400, NOW).should eq("for 41 days")
      Hotdish::Web::Presenters::VmList.state_note("running", NOW - 86_400 - 30, NOW).should eq("for 1 day")
      Hotdish::Web::Presenters::VmList.state_note("running", NOW - 11 * 3600 - 59, NOW).should eq("for 11 h")
      Hotdish::Web::Presenters::VmList.state_note("running", NOW - 5 * 60, NOW).should eq("for 5 min")
      Hotdish::Web::Presenters::VmList.state_note("running", NOW - 12, NOW).should eq("for less than a minute")
      Hotdish::Web::Presenters::VmList.state_note("running", NOW + 30, NOW).should eq("for less than a minute")
    end

    it "gives a date for stopped and failed VMs" do
      stamp = Time.utc(2026, 12, 2, 12, 0, 0).to_unix
      Hotdish::Web::Presenters::VmList.state_note("shut_off", stamp, NOW).should eq("since Dec 2")
      Hotdish::Web::Presenters::VmList.state_note("failed", stamp, NOW).should eq("since Dec 2")
      Hotdish::Web::Presenters::VmList.state_note("shut_off", Time.utc(2025, 12, 2, 12, 0, 0).to_unix, NOW).should eq("since Dec 2, 2025")
    end

    it "says nothing when the change time is unknown" do
      Hotdish::Web::Presenters::VmList.state_note("running", nil, NOW).should be_nil
    end
  end
end

private def described_sort(column : String, dir : String) : Array(Hotdish::Web::Presenters::VmRow)
  Hotdish::Web::Presenters::VmList.sort(fleet, params("sort=#{column}&dir=#{dir}"))
end

private def filtered(query : String) : Array(Hotdish::Web::Presenters::VmRow)
  Hotdish::Web::Presenters::VmList.filter(fleet, params(query), NO_LABELS, NOW)
end

describe "vm list view" do
  it "shows the OS under the name and the time in state under the state" do
    running = list_row(list_vm("web-01", 1_i64, locked: true), cpu: 41.4, last: NOW - 3600)
    stopped = list_row(list_vm("win-build", 2_i64), state: "shut_off", image: "iso")
    html = WebSpec.render_vms_index([running, stopped], since: {1_i64 => NOW - 41 * 86_400, 2_i64 => Time.utc(2026, 12, 2, 12, 0, 0).to_unix}, now: NOW)
    html.should contain(%(<div class="small fw-normal text-body-secondary">Ubuntu 24.04 LTS</div>))
    html.should contain(%(<div class="small fw-normal text-body-secondary">Installed from an ISO</div>))
    html.should contain(%(<div class="small text-body-secondary">for 41 days</div>))
    html.should contain(%(<div class="small text-body-secondary">since Dec 2</div>))
    html.should contain("Protected")
    html.should contain(%(<td class="d-none d-lg-table-cell text-end" data-vm-field="cpu">41%</td>))
    html.should contain(%(<td class="d-none d-lg-table-cell text-end text-body-secondary" data-vm-field="cpu">-</td>))
  end

  it "shows a scheduled restart next to the time in state, and nothing when changes only wait" do
    row = Hotdish::Web::Presenters::VmRow.new(list_vm("web-01", 1_i64), "local", "ubuntu-24.04", "running", nil, nil, nil, false, true, NOW + 3600)
    html = WebSpec.render_vms_index([row], since: {1_i64 => NOW - 3 * 86_400}, now: NOW)
    html.should contain("for 3 days")
    html.should contain("Restarts ")
    WebSpec.render_vms_index([row.copy_with(restart_at: nil)], now: NOW).should_not contain("estart")
  end

  it "leaves the time line out when it isn't known" do
    html = WebSpec.render_vms_index([list_row(list_vm("web-01", 1_i64))])
    html.should_not contain("for less than")
    html.should_not contain(%(<div class="small text-body-secondary">for))
  end

  it "makes the sortable headers links that keep the other params, with aria-sort on the active one" do
    html = WebSpec.render_vms_index(fleet, query: "web", view: "running", filtered: true, sort: "size", dir: "desc", system_filter: "Debian 12 (bookworm)", backups_filter: "stale", hosts: [WebSpec.host, WebSpec.host("pv1", id: 2_i64)])
    html.should contain(%(<th class="d-none d-lg-table-cell" aria-sort="descending"><a class="link-body-emphasis text-decoration-none dropdown-toggle fw-semibold" href="/vms?q=web&amp;system=Debian+12+%28bookworm%29&amp;backups=stale&amp;view=running&amp;sort=size&amp;dir=asc">Size<span class="visually-hidden">, sorted descending</span></a></th>))
    html.should contain(%(href="/vms?q=web&amp;system=Debian+12+%28bookworm%29&amp;backups=stale&amp;view=running">Name</a>))
    html.should contain(%(>CPU</a>))
    html.scan(/aria-sort=/).size.should eq(1)
  end

  it "marks ascending with the up caret and says so for screen readers" do
    html = WebSpec.render_vms_index(fleet, sort: "cpu", dir: "asc")
    html.should contain(%(aria-sort="ascending"))
    html.should contain(%(<span class="dropup"><a class="link-body-emphasis text-decoration-none dropdown-toggle fw-semibold" href="/vms?sort=cpu&amp;dir=desc">CPU<span class="visually-hidden">, sorted ascending</span></a></span>))
  end

  it "only offers the host sort and filter with more than one host" do
    one = WebSpec.render_vms_index(fleet)
    one.should_not contain("filter_host")
    one.should_not contain("sort=host")
    many = WebSpec.render_vms_index(fleet, hosts: [WebSpec.host, WebSpec.host("pv1", id: 2_i64)])
    many.should contain("filter_host")
    many.should contain("sort=host")
  end

  it "offers the systems in use and the backup states as compact dropdowns of links" do
    html = WebSpec.render_vms_index(fleet, system_filter: "Debian 12 (bookworm)", backups_filter: "never", filtered: true)
    html.should contain(%(id="filter_system" type="button" data-bs-toggle="dropdown" aria-expanded="false">System <span class="text-body-secondary">Debian 12 (bookworm)</span></button>))
    html.should contain(%(<a class="dropdown-item" href="/vms?backups=never">All</a>))
    html.should contain(%(<a class="dropdown-item active" href="/vms?system=Debian+12+%28bookworm%29&amp;backups=never">Debian 12 (bookworm)</a>))
    html.should contain(%(href="/vms?system=Installed+from+an+ISO&amp;backups=never">Installed from an ISO</a>))
    html.should contain(%(id="filter_backups" type="button" data-bs-toggle="dropdown" aria-expanded="false">Backups <span class="text-body-secondary">Never backed up</span></button>))
    html.should contain(%(<a class="dropdown-item active" href="/vms?system=Debian+12+%28bookworm%29&amp;backups=never">Never backed up</a>))
    html.should contain(%(href="/vms?system=Debian+12+%28bookworm%29&amp;backups=stale">Older than 2 days</a>))
    html.should contain(%(href="/vms?system=Debian+12+%28bookworm%29&amp;backups=failed">Last one failed</a>))
    html.should contain(%(<a class="dropdown-item" href="/vms?system=Debian+12+%28bookworm%29">Any</a>))
    html.should contain(%(<a class="btn btn-link" href="/vms">Clear filters</a>))
    html.should_not contain("<select")
  end

  it "shows All and Any as the muted value when nothing is filtered" do
    html = WebSpec.render_vms_index(fleet, hosts: [WebSpec.host, WebSpec.host("pv1", id: 2_i64)])
    html.should contain(%(>Host <span class="text-body-secondary">All</span></button>))
    html.should contain(%(>System <span class="text-body-secondary">All</span></button>))
    html.should contain(%(>Backups <span class="text-body-secondary">Any</span></button>))
    html.should contain(%(placeholder="Name, address or note"))
    html.should contain(%(<span class="small text-body-secondary ms-auto">Updated live</span>))
    html.should_not contain("Clear filters")
  end

  it "carries the view, sort and filters through the search form" do
    html = WebSpec.render_vms_index(fleet, view: "running", sort: "cpu", dir: "desc", backups_filter: "failed", filtered: true)
    form = html[html.index!(%(role="search")), html.index!(%(id="filter_query")) - html.index!(%(role="search"))]
    form.should contain(%(<input type="hidden" name="view" value="running">))
    form.should contain(%(<input type="hidden" name="sort" value="cpu">))
    form.should contain(%(<input type="hidden" name="dir" value="desc">))
    form.should contain(%(<input type="hidden" name="backups" value="failed">))
  end

  it "renders a checkbox per row tied to the bulk form, a select all box and the bar" do
    html = WebSpec.render_vms_index(fleet.first(2), sort: "cpu", dir: "desc", query: "web", filtered: true)
    html.should contain(%(<form id="bulk_form" method="post" action="/vms/bulk" data-bulk-form>))
    html.should contain(%(name="_csrf" value="csrf-token-value"))
    html.should contain(%(<input type="hidden" name="q" value="web">))
    html.should contain(%(<input type="hidden" name="sort" value="cpu">))
    html.should contain(%(<input class="form-check-input" type="checkbox" form="bulk_form" name="vm_names[]" value="web-01" aria-label="Select web-01" data-bulk-row>))
    html.should contain(%(<input class="form-check-input" type="checkbox" aria-label="Select all VMs" data-bulk-all>))
    html.should contain(%(data-bulk-bar))
    html.should contain(%(name="action" value="snapshot">Snapshot</button>))
    html.should contain(%(name="action" value="backup">Back up now</button>))
    html.should contain(%(name="action" value="reboot" data-bulk-confirm>Reboot</button>))
    html.should contain(%(type="reset" form="bulk_form">Clear</button>))
    html.should_not contain("Move to host")
  end

  it "doesn't nest the bulk form inside the table" do
    html = WebSpec.render_vms_index(fleet)
    table = html[html.index("<table").not_nil!..html.index("</table>").not_nil!]
    table.should_not contain(%(id="bulk_form"))
  end

  it "leaves the bulk bar out when there are no VMs" do
    html = WebSpec.render_vms_index([] of Hotdish::Web::Presenters::VmRow)
    html.should_not contain("data-bulk-bar")
    html.should contain("No VMs yet")
  end

  it "shows Never in a warning color and escapes the search text" do
    html = WebSpec.render_vms_index([list_row(list_vm("web-01", 1_i64))], query: WebSpec::XSS, filtered: true)
    html.should contain(%(text-warning-emphasis">Never</td>))
    html.should_not contain("<script>alert")
  end
end

private def listed(browser : WebBrowser, path : String) : Array(String)
  browser.get(path).body.scan(/name="vm_names\[\]" value="([^"]+)" aria-label=/).map(&.[1])
end

describe "vm list over http" do
  before_each do
    WebHttp.setup
    {"web01", "db01", "cache01"}.each { |name| WebHttp.vm(name) }
    Hotdish.db.writer.exec("UPDATE vms SET vcpus = 4 WHERE name = 'db01'")
    Hotdish.db.writer.exec("UPDATE vms SET vcpus = 1 WHERE name = 'cache01'")
  end

  it "sorts by name ascending by default and flips with dir" do
    browser = WebBrowser.session
    listed(browser, "/vms").should eq(["cache01", "db01", "web01"])
    listed(browser, "/vms?sort=name&dir=desc").should eq(["web01", "db01", "cache01"])
  end

  it "sorts by size and keeps ties in name order" do
    browser = WebBrowser.session
    listed(browser, "/vms?sort=size").should eq(["cache01", "web01", "db01"])
    listed(browser, "/vms?sort=size&dir=desc").should eq(["db01", "web01", "cache01"])
  end

  it "sorts by cpu from live stats with missing readings last" do
    WebSpec.sample_vm(WebSpec.domain_stats("web01").copy_with(cpu_percent: 80.0))
    WebSpec.sample_vm(WebSpec.domain_stats("db01").copy_with(cpu_percent: 5.0))
    browser = WebBrowser.session
    listed(browser, "/vms?sort=cpu").should eq(["db01", "web01", "cache01"])
    listed(browser, "/vms?sort=cpu&dir=desc").should eq(["web01", "db01", "cache01"])
  end

  it "filters by backups and keeps the sort and the filter in the column links" do
    {"web01" => 5 * 86_400, "db01" => 3600}.each do |name, age|
      vm = Hotdish::VMs::Repo.find_by_name!(name)
      id = Hotdish::Backups::Store.insert_backup(1_i64, vm.id, name, "manual", "pending-#{name}")
      Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', started_at = ?, finished_at = ? WHERE id = ?", Time.utc.to_unix - age, Time.utc.to_unix - age, id)
    end
    browser = WebBrowser.session
    listed(browser, "/vms?backups=stale").should eq(["web01"])
    listed(browser, "/vms?backups=never").should eq(["cache01"])
    listed(browser, "/vms?backups=never&sort=name&dir=desc&q=cache").should eq(["cache01"])
    listed(browser, "/vms?backups=stale&q=db").should be_empty
    body = browser.get("/vms?backups=never&sort=size&dir=desc").body
    body.should contain(%(href="/vms?backups=never&amp;sort=size&amp;dir=asc"))
    body.should contain(%(href="/vms?backups=never&amp;view=running&amp;sort=size&amp;dir=desc"))
  end

  it "filters by system" do
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name LIKE 'debian%' LIMIT 1) WHERE name = 'db01'")
    browser = WebBrowser.session
    label = Hotdish::Web::Presenters::VMPresenter.os_labels[Hotdish::VMs::Repo.find_by_name!("db01").image_id]
    listed(browser, "/vms?system=#{URI.encode_www_form(label)}").should eq(["db01"])
    browser.get("/vms").body.should contain(%(">#{label}</a></li>))
  end

  it "shows how long a VM has been in its state" do
    Hotdish.db.writer.exec("UPDATE vms SET state_changed_at = ? WHERE name = 'web01'", Time.utc.to_unix - 3 * 86_400 - 60)
    WebBrowser.session.get("/vms").body.should contain("for 3 days")
  end

  it "survives junk in the sort and filter params" do
    browser = WebBrowser.session
    reply = browser.get("/vms?sort=%27%3Bdrop&dir=up&backups=zzz&host=nope&view=%3Cb%3E")
    reply.status.should eq(200)
    listed(browser, "/vms?sort=%27%3Bdrop&dir=up&backups=zzz&host=nope&view=%3Cb%3E").should eq(["cache01", "db01", "web01"])
  end
end

describe "vm list rows by state" do
  it "offers More for running, View log with the step for setting up, Start for stopped, and the failed backup time" do
    running = list_row(list_vm("web-01", 1_i64), failed: true, last: NOW - 86_400)
    setting_up = list_row(list_vm("api-staging", 2_i64), state: "provisioning")
    stopped = list_row(list_vm("win-build", 3_i64), state: "shut_off")
    html = WebSpec.render_vms_index([running, setting_up, stopped], failed_times: {1_i64 => Time.utc.to_unix - 7 * 3600 - 60}, step_notes: {2_i64 => "step 4 of 6"} of Int64 => String?, now: NOW)
    html.should contain(%(aria-label="More actions for web-01">More</button>))
    html.should contain(%(<li><a class="dropdown-item" href="/vms/web-01">Open</a></li>))
    html.should contain(%(<button class="dropdown-item" type="submit" name="action" value="reboot">Reboot</button>))
    html.should contain(%(text-danger-emphasis text-nowrap">Failed 7 h ago</td>))
    html.should contain(%(<span class="dot bg-warning"></span>Setting up))
    html.should contain(%(<div class="small text-body-secondary">step 4 of 6</div>))
    html.should contain(%(<td class="d-none d-xl-table-cell text-body-secondary">Not yet</td>))
    html.should contain(%(<a class="btn btn-sm btn-outline-secondary" href="/vms/api-staging">View log</a>))
    html.should contain(%(action="/vms/win-build/start"))
    html.should contain(%(data-vm-row="web-01"))
    html.should contain("Showing 3 of 3. Click a column name to sort. Shift-click a checkbox to select a range.")
  end

  it "matches notes in the search" do
    noted = list_row(list_vm("web-01", 1_i64).copy_with(notes: "Runs the Billing cron"))
    other = list_row(list_vm("db-01", 2_i64))
    params = Hotdish::Web::Presenters::VmList::Params.new(q: "billing")
    Hotdish::Web::Presenters::VmList.filter([noted, other], params).map(&.vm.name).should eq(["web-01"])
  end
end
