require "./support/all"
require "./support/query_tracking"
require "../../src/hotdish/web/controllers/hosts_controller"

private def insert_vm(name : String = "web01", status : String = "ready") : Hotdish::VMs::VM
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 4096, 40, ?)", name, "52:54:00:#{Random::Secure.hex(3).scan(/../).map(&.[0]).join(":")}", status)
  Hotdish::VMs::Repo.find_by_name!(name)
end

describe Hotdish::Web::Presenters::VMPresenter do
  it "charts the hottest sensor per chip, with every sensor of a busy chip in its own detail chart" do
    Hotdish::Web::Presenters::HostPresenter.charts(1_i64, "1h").map(&.title).reject(&.starts_with?("Temperature")).size.should eq(5)
    Hotdish::Web::Presenters::HostPresenter.charts(1_i64, "1h").any?(&.detail).should be_false
    [
      "temphot:coretemp 1", "temphot:coretemp 2", "temphot:nvme 1",
      "temp:coretemp 1 Package id 0", "temp:coretemp 1 Core 0", "temp:coretemp 1 Core 1",
      "temp:coretemp 2 Package id 1", "temp:coretemp 2 Core 0",
      "temp:nvme 1 Composite",
    ].each { |metric| WebSpec.stored_metric("host", metric, 3600_i64, 40.0, table: "metrics_1h") }
    charts = Hotdish::Web::Presenters::HostPresenter.charts(1_i64, "1h")
    headline = charts.find!(&.title.starts_with?("Temperature"))
    headline.detail.should be_false
    headline.unit.should eq("celsius")
    series = JSON.parse(headline.series_json).as_a
    series.map(&.["label"].as_s).should eq(["coretemp 1", "coretemp 2", "nvme 1"])
    series[0]["metric"].as_s.should eq("temphot:coretemp 1")
    series[0]["url"].as_s.should contain("metric=temphot%3Acoretemp+1")
    details = charts.select(&.detail)
    details.map(&.title).should eq(["coretemp 1, every sensor", "coretemp 2, every sensor"])
    JSON.parse(details[0].series_json).as_a.map(&.["label"].as_s).should eq(["Core 0", "Core 1", "Package id 0"])
    JSON.parse(details[1].series_json).as_a.map(&.["label"].as_s).should eq(["Core 0", "Package id 1"])
  end

  it "uses the domain state for a ready VM and the status otherwise" do
    ready = insert_vm("web01")
    failed = insert_vm("web02", "failed")
    Hotdish::Web::Presenters::VMPresenter.state(ready, nil).should eq("unknown")
    Hotdish::Web::Presenters::VMPresenter.state(ready, WebSpec.domain_stats).should eq("running")
    Hotdish::Web::Presenters::VMPresenter.state(ready, WebSpec.domain_stats(state: Hotdish::HostTypes::DomainState::ShutOff)).should eq("shut_off")
    Hotdish::Web::Presenters::VMPresenter.state(failed, WebSpec.domain_stats).should eq("failed")
  end

  it "says shutting down while a stopped VM is still up or libvirt reports it" do
    ready = insert_vm("web01")
    Hotdish::Web::Presenters::VMPresenter.state(ready, WebSpec.domain_stats(state: Hotdish::HostTypes::DomainState::Shutdown)).should eq("shutting_down")
    Hotdish.db.writer.exec("UPDATE vms SET desired_state = 'stopped' WHERE id = ?", ready.id)
    stopping = Hotdish::VMs::Repo.find_by_name!("web01")
    Hotdish::Web::Presenters::VMPresenter.state(stopping, WebSpec.domain_stats).should eq("shutting_down")
    Hotdish::Web::Presenters::VMPresenter.state(stopping, WebSpec.domain_stats(state: Hotdish::HostTypes::DomainState::ShutOff)).should eq("shut_off")
  end

  it "says host offline instead of the last state it heard" do
    ready = insert_vm("web01")
    Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE id = ?", ready.host_id)
    Hotdish::Web::Presenters::VMPresenter.state(ready, WebSpec.domain_stats).should eq("host_offline")
    Hotdish.db.writer.exec("UPDATE hosts SET status = 'online' WHERE id = ?", ready.host_id)
    Hotdish::Web::Presenters::VMPresenter.state(ready, WebSpec.domain_stats).should eq("running")
  end

  it "builds rows with host, image, stats and backup times" do
    insert_vm("web01")
    WebSpec.sample_vm(WebSpec.domain_stats)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, 1, 'web01', 'manual', 'p/', 'succeeded', 90, 100)")
    row = Hotdish::Web::Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all).first
    row.host_name.should eq("local")
    row.image_name.should eq("ubuntu-24.04")
    row.state.should eq("running")
    row.last_backup.should eq(100)
    row.next_backup.not_nil!.should be > Time.utc.to_unix
  end

  it "serializes a VM for the API" do
    insert_vm("web01")
    WebSpec.sample_vm(WebSpec.domain_stats)
    json = JSON.parse(Hotdish::Web::Presenters::VMPresenter.json(Hotdish::Web::Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all).first).to_json)
    json["name"].should eq("web01")
    json["state"].should eq("running")
    json["status"].should eq("ready")
    json["ram_mb"].should eq(4096)
    json["cpu_percent"].should eq(12.5)
    json["protected"].should eq(true)
    json["ip_address"].raw.should be_nil
    json["last_backup_at"].raw.should be_nil
  end

  it "lists free addresses per host and caps them" do
    Hotdish::VMs::IpPool.add_subnet(1_i64, "10.0.0.0/29", "10.0.0.1", ["1.1.1.1"], ["10.0.0.2"], Hotdish::Audit::Actor.system)
    found, truncated = Hotdish::Web::Presenters::VMPresenter.free_addresses(nil)
    truncated.should be_false
    found.map(&.address).should_not contain("10.0.0.1")
    found.map(&.address).should_not contain("10.0.0.2")
    found.map(&.address).should contain("10.0.0.3")
    found.all? { |entry| entry.host_id == 1 && entry.subnet == "10.0.0.0/29" }.should be_true
  end

  it "sums disk and network series for sparklines" do
    vm = insert_vm("web01")
    Hotdish::Monitoring.clock = -> { Time.unix(10_000) }
    WebSpec.stored_metric("vm:web01", "disk_read", 9_001_i64, 1.0)
    WebSpec.stored_metric("vm:web01", "disk_read", 9_002_i64, 2.0)
    WebSpec.stored_metric("vm:web01", "disk_write", 9_002_i64, 5.0)
    WebSpec.stored_metric("vm:web01", "disk_write", 9_003_i64, 1.0)
    Hotdish::Web::Presenters::VMPresenter.series(vm, ["disk_read", "disk_write"], 1.hour).should eq([1.0, 7.0, 1.0])
  end

  it "reads the history from the audit log by VM name" do
    Hotdish::Audit.record("vm.start", Hotdish::Audit::Actor.new("admin"), "web01", {"note" => "<b>hi</b>"})
    Hotdish::Audit.record("backup.schedule", Hotdish::Audit::Actor.new("admin"), "vm:web01")
    Hotdish::Audit.record("vm.start", Hotdish::Audit::Actor.new("admin"), "web02")
    rows = Hotdish::Web::Presenters::VMPresenter.history("web01", 0_i64)
    rows.map(&.action).should eq(["backup.schedule", "vm.start"])
    rows.last.summary.should eq("note: <b>hi</b>")
  end

  it "builds chart series urls for the metrics API" do
    vm = insert_vm("web01")
    charts = Hotdish::Web::Presenters::VMPresenter.charts(vm, "24h")
    charts.map(&.title).should eq(["CPU usage", "Memory usage", "Network", "Disk"])
    parsed = JSON.parse(charts[3].series_json).as_a
    parsed.map { |entry| entry["metric"].as_s }.should eq(["disk_read", "disk_write"])
    parsed.map { |entry| entry["label"].as_s }.should eq(["Read", "Write"])
    parsed.first["url"].as_s.should contain("/api/v1/metrics?")
    parsed.first["url"].as_s.should contain("subject=vm%3Aweb01")
    parsed.first["url"].as_s.should contain("range=24h")
  end

  it "gives the cpu and memory charts the VM's size so percentages can show real amounts" do
    vm = insert_vm("web01")
    charts = Hotdish::Web::Presenters::VMPresenter.charts(vm, "1h")
    charts.map { |chart| {chart.capacity, chart.capacity_unit} }.should eq([{2.0, "vCPU"}, {4096.0 * 1_048_576, "bytes"}, {nil, ""}, {nil, ""}])
  end

  it "gives the host cpu and memory charts the host's size when it has reported stats" do
    Hotdish::Web::Presenters::HostPresenter.charts(1_i64, "1h").first(2).map(&.capacity).should eq([nil, nil])
    charts = Hotdish::Web::Presenters::HostPresenter.charts(1_i64, "1h", nil, nil, WebSpec.host_stats)
    charts.first(2).map { |chart| {chart.capacity, chart.capacity_unit} }.should eq([{8.0, "threads"}, {16_777_216.0 * 1024, "bytes"}])
    charts[2].capacity.should be_nil
  end

  it "builds chart urls for a custom range" do
    vm = insert_vm("web01")
    url = JSON.parse(Hotdish::Web::Presenters::VMPresenter.charts(vm, "custom", 1000_i64, 5000_i64)[0].series_json)[0]["url"].as_s
    url.should contain("from=1000")
    url.should contain("to=5000")
    url.should_not contain("range=")
    Hotdish::Web::Presenters::VMPresenter.period_params("custom").should eq({"range" => "custom"})
  end

  it "offers every preset plus a custom range" do
    Hotdish::Web::Presenters::VMPresenter::PERIODS.keys.should eq(["5m", "15m", "30m", "1h", "3h", "6h", "12h", "24h", "3d", "7d", "14d", "30d", "90d", "custom"])
    Hotdish::Web::Presenters::VMPresenter::PERIODS["custom"].should eq("Custom range")
  end

  it "reads a custom range from the page params and falls back with a message" do
    vm = insert_vm("web01")
    now = Time.utc.to_unix
    page = Hotdish::Web::Presenters::VMPresenter.page(vm, "charts", "", nil, (now - 7200).to_s, (now - 3600).to_s)
    page.range.should eq("custom")
    page.range_from.should eq(now - 7200)
    page.range_to.should eq(now - 3600)
    page.range_error.should be_nil
    JSON.parse(page.charts[0].series_json)[0]["url"].as_s.should contain("from=#{now - 7200}")
    bad = Hotdish::Web::Presenters::VMPresenter.page(vm, "charts", "", nil, now.to_s, (now - 600).to_s)
    bad.range.should eq("1h")
    bad.range_from.should be_nil
    bad.range_error.should eq("The end has to be after the start.")
    preset = Hotdish::Web::Presenters::VMPresenter.page(vm, "charts", "12h", nil, (now - 7200).to_s, (now - 3600).to_s)
    preset.range.should eq("12h")
    preset.range_from.should be_nil
    Hotdish::Web::Presenters::VMPresenter.resolve_period("3d", nil, nil, now).should eq({"3d", nil, nil, nil})
  end

  it "turns service messages into sentences" do
    Hotdish::Web::Presenters::VMPresenter.sentence("the pool is empty").should eq("The pool is empty.")
    Hotdish::Web::Presenters::VMPresenter.sentence("Already done.").should eq("Already done.")
    Hotdish::Web::Presenters::VMPresenter.sentence(nil).should eq("No reason was given.")
  end

  it "leaves a message alone when it starts with a host or VM name" do
    Hotdish.db.writer.exec("INSERT INTO hosts (name, kind, status) VALUES ('pv-2.example', 'remote', 'online')")
    insert_vm("db")
    Hotdish::Web::Presenters::VMPresenter.sentence("local isn't taking new VMs").should eq("local isn't taking new VMs.")
    Hotdish::Web::Presenters::VMPresenter.sentence("local's agent is too old").should eq("local's agent is too old.")
    Hotdish::Web::Presenters::VMPresenter.sentence("db is still running").should eq("db is still running.")
    Hotdish::Web::Presenters::VMPresenter.sentence("web01 is busy").should eq("web01 is busy.")
    Hotdish::Web::Presenters::VMPresenter.sentence("pv-2.example isn't connected").should eq("pv-2.example isn't connected.")
    Hotdish::Web::Presenters::VMPresenter.sentence("couldn't reach local").should eq("Couldn't reach local.")
    Hotdish::Web::Presenters::VMPresenter.sentence("update local first").should eq("Update local first.")
    Hotdish::Web::Presenters::VMPresenter.sentence("dbs are fine").should eq("Dbs are fine.")
  end

  it "formats a batch with one name lookup and preserves individual sentence behavior" do
    insert_vm("db")
    messages = ["local isn't connected", "local's agent is old", "db is running", "web01 is busy", "couldn't reach local", "Already done.", "Ready?", "", "  ", nil]
    expected = messages.to_h { |message| {message, Hotdish::Web::Presenters::VMPresenter.sentence(message)} }
    queries = [] of String
    previous = Fiber.current.web_render_queries
    begin
      Fiber.current.web_render_queries = queries
      actual = Hotdish::Web::Presenters::VMPresenter.sentences(messages)
      actual.should eq(expected)
      queries.size.should eq(1)
    ensure
      Fiber.current.web_render_queries = previous
    end
    WebSpec.without_queries do
      Hotdish::Web::Presenters::VMPresenter.sentence("db is running", Set{"db"}).should eq("db is running.")
      Hotdish::Web::Presenters::VMPresenter.sentences([] of String).should be_empty
    end
  end

  it "loads the page data for the requested tab only" do
    vm = insert_vm("web01")
    page = Hotdish::Web::Presenters::VMPresenter.page(vm, "settings", "1h")
    page.tab.should eq("settings")
    page.ssh_keys.should eq([] of Hotdish::SSHKeys::Key)
    page.charts.should be_empty
    page.host_name.should eq("local")
    page.section.should eq("details")
    Hotdish::Web::Presenters::VMPresenter.page(vm, "settings", "1h", section: "bogus").section.should eq("details")
    Hotdish::Web::Presenters::VMPresenter.page(vm, "settings", "1h", section: "access").section.should eq("access")
    Hotdish::Web::Presenters::VMPresenter.page(vm, "bogus", "9y").tab.should eq("overview")
    overview = Hotdish::Web::Presenters::VMPresenter.page(vm, "overview", "9y")
    overview.charts.map(&.title).should eq(["CPU", "Network"])
    overview.sparks.should be_empty
    Hotdish::Web::Presenters::VMPresenter.page(vm.copy_with(created_at: Time.utc.to_unix - 200_000), "overview", "").range.should eq("24h")
    Hotdish::Web::Presenters::VMPresenter.page(vm.copy_with(created_at: Time.utc.to_unix - 600), "overview", "").range.should eq("1h")
    Hotdish::Web::Presenters::VMPresenter.page(vm, "monitoring", "").range.should eq("1h")
  end

  it "maps the old tab keys onto the new tabs and sections" do
    vm = insert_vm("web01")
    pages = Hotdish::Web::Presenters::VMPresenter
    pages.page(vm, "charts", "1h").tab.should eq("monitoring")
    pages.page(vm, "backups", "1h").tab.should eq("protect")
    pages.page(vm, "snapshots", "1h").tab.should eq("protect")
    pages.page(vm, "history", "1h").tab.should eq("overview")
    run = pages.page(vm, "run", "1h")
    run.tab.should eq("settings")
    run.section.should eq("setup")
    pages.tab_keys.should eq(["overview", "monitoring", "console", "network", "protect", "settings"])
    pages.tab?("charts").should be_true
    pages.tab?("bogus").should be_false
  end

  it "loads backups and snapshots for the protect tab" do
    vm = insert_vm("web01")
    page = Hotdish::Web::Presenters::VMPresenter.page(vm, "protect", "1h")
    page.backups_tab.should_not be_nil
    page.snapshot_rows.should be_empty
  end

  it "reads the last backup, its failure and the next one for the page header" do
    vm = insert_vm("web01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'manual', 'p/', 'succeeded', 90, 100)", vm.id)
    page = Hotdish::Web::Presenters::VMPresenter.page(vm, "network", "1h")
    page.last_backup_failed?.should be_false
    page.last_success.not_nil!.finished_at.should eq(100)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'scheduled', 'q/', 'failed', 190, 200)", vm.id)
    failed = Hotdish::Web::Presenters::VMPresenter.page(vm, "network", "1h")
    failed.last_backup_failed?.should be_true
    failed.last_success.not_nil!.finished_at.should eq(100)
    failed.next_backup_at.not_nil!.should be > Time.utc.to_unix
    failed.backup_schedule.should_not be_nil
  end

  it "merges jobs and audit actions into the activity list and skips actions a job already covers" do
    vm = insert_vm("web01")
    Hotdish::Audit.record("vm.reboot", Hotdish::Audit::Actor.new("admin"), "web01")
    Hotdish::Audit.record("vm.created", Hotdish::Audit::Actor.new("admin"), "web01")
    Hotdish::Audit.record("vm.run_command", Hotdish::Audit::Actor.new("admin"), "web01", result: Hotdish::Audit::Result::Failed)
    job = WebSpec.job(kind: "backup", status: "succeeded")
    rows = Hotdish::Web::Presenters::VMPresenter.activity(Hotdish::Web::Presenters::VMPresenter.history("web01", 0_i64), [job])
    rows.map(&.what).sort.should eq(["Backup finished", "Reboot", "Run command failed"])
    rows.find!(&.what.==("Backup finished")).href.should eq("/jobs/7")
    rows.find!(&.what.==("Reboot")).href.should be_nil
    rows.find!(&.what.==("Run command failed")).result.should eq("failed")
    Hotdish::Web::Presenters::VMPresenter.page(vm, "overview", "1h").activity.map(&.what).sort.should eq(["Reboot", "Run command failed"])
  end

  it "caps the activity list" do
    jobs = (1..15).map { |id| WebSpec.job(id: id.to_i64, kind: "backup", status: "succeeded") }
    Hotdish::Web::Presenters::VMPresenter.activity([] of Hotdish::Web::Presenters::HistoryRow, jobs).size.should eq(10)
  end

  it "flags VMs whose latest backup failed and filters by view and search text" do
    vm = insert_vm("web01")
    other = insert_vm("db01")
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'manual', 'p/', 'succeeded', 90, 100)", vm.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'web01', 'manual', 'q/', 'failed', 190, 200)", vm.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'db01', 'manual', 'r/', 'failed', 90, 100)", other.id)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at, finished_at) VALUES (1, ?, 'db01', 'manual', 's/', 'succeeded', 190, 200)", other.id)
    rows = Hotdish::Web::Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all)
    web = rows.find!(&.vm.name.==("web01"))
    web.backup_failed.should be_true
    web.needs_attention?.should be_true
    rows.find!(&.vm.name.==("db01")).needs_attention?.should be_false
    Hotdish::Web::Presenters::VMPresenter.view_match?(web, "attention").should be_true
    Hotdish::Web::Presenters::VMPresenter.view_match?(web, "stopped").should be_false
    Hotdish::Web::Presenters::VMPresenter.view_match?(web, "all").should be_true
    Hotdish::Web::Presenters::VMPresenter.query_match?(web, "WEB").should be_true
    Hotdish::Web::Presenters::VMPresenter.query_match?(web, "db0").should be_false
    Hotdish::Web::Presenters::VMPresenter.query_match?(web, "").should be_true
  end

  it "names the size card a form matches" do
    pages = Hotdish::Web::Presenters::VMPresenter
    pages.size_preset("2", "4G", "40G").should eq("medium")
    pages.size_preset("4", "8g", "80G").should eq("large")
    pages.size_preset("3", "4G", "40G").should eq("custom")
  end
end

describe Hotdish::Web::Presenters::BackupsPresenter do
  it "offers online hosts and their free addresses for a restore" do
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'rack', 'remote'), (3, 'shelf', 'remote')")
    offline = VMSpec::StubHost.new(3_i64, "shelf")
    offline.is_online = false
    Hotdish::Hosts.clear
    [VMSpec::StubHost.new, VMSpec::StubHost.new(2_i64, "rack"), offline].each { |host| Hotdish::Hosts.register(host) }
    [{1, "10.1.0"}, {2, "10.2.0"}, {3, "10.3.0"}].each do |(host_id, net)|
      subnet = Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns, vlan) VALUES (?, ?, ?, '[]', ?)", host_id, "#{net}.0/24", "#{net}.1", host_id == 2 ? 40 : nil).last_insert_id
      (2..4).each { |last| Hotdish.db.writer.exec("INSERT INTO ips (subnet_id, address, position, state) VALUES (?, ?, ?, ?)", subnet, "#{net}.#{last}", last, last == 2 && host_id == 1 ? "used" : "free") }
    end
    vm = insert_vm("web01")
    tab = Hotdish::Web::Presenters::BackupsPresenter.tab(vm, 2)
    tab.available_hosts.map(&.name).should eq(["local", "rack"])
    tab.hosts.map(&.name).should eq(["local", "rack", "shelf"])
    tab.hosts.last.reason.should eq("offline")
    tab.rates.keys.should eq([1_i64, 2_i64])
    tab.host_id.should eq(1)
    tab.free_addresses.map(&.address).should eq(["10.1.0.3", "10.1.0.4", "10.2.0.2", "10.2.0.3"])
    tab.free_addresses.map(&.host_id).uniq.should eq([1_i64, 2_i64])
    tab.free_addresses[2].label.should eq("10.2.0.2 (10.2.0.0/24, VLAN 40)")
    tab.ip_truncated.should be_true
    tab.can_restore?.should be_true
    Hotdish::Web::Presenters::BackupsPresenter.tab(vm, 10).ip_truncated.should be_false
    Hotdish::Hosts.clear
    Hotdish::Web::Presenters::BackupsPresenter.tab(vm, 10).can_restore?.should be_false
  end
end

describe Hotdish::Web::Api do
  it "maps service errors to status codes" do
    status = ->(error : Exception) { Hotdish::Web::Api.status_for(error) }
    status.call(Hotdish::VMs::ValidationError.new("x")).should eq(422)
    status.call(Hotdish::VMs::ProtectedError.new("x")).should eq(409)
    status.call(Hotdish::VMs::CapacityError.new(["x"])).should eq(409)
    status.call(Hotdish::VMs::PoolEmptyError.new("x")).should eq(409)
    status.call(Hotdish::VMs::AgentDeadError.new("x")).should eq(409)
    status.call(Hotdish::VMs::BusyError.new("x")).should eq(409)
    status.call(Hotdish::VMs::NotFoundError.new("x")).should eq(404)
    status.call(Hotdish::Host::Error.new("x")).should eq(502)
  end

  it "wraps API calls with JSON errors and statuses" do
    env = WebSpec.env
    body = Hotdish::Web::Api.call(env) { raise Hotdish::VMs::CapacityError.new(["no ram", "no disk"]) }
    env.response.status_code.should eq(409)
    JSON.parse(body)["reasons"].as_a.map(&.as_s).should eq(["no ram", "no disk"])
    env = WebSpec.env
    body = Hotdish::Web::Api.call(env) { raise Hotdish::VMs::ValidationError.new("bad") }
    env.response.status_code.should eq(422)
    JSON.parse(body)["error"].should eq("bad")
  end
end

describe "pages inside the layout" do
  it "renders the pages that don't need route params" do
    insert_vm("web01")
    WebSpec.sample_host(WebSpec.host_stats)
    WebSpec.sample_vm(WebSpec.domain_stats)
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:1", "Disk is at 91%", 1_i64)

    dashboard = Hotdish::Web::Controllers::DashboardController.new(WebSpec.env).index
    dashboard.should contain("<title>Dashboard - Hot Dish</title>")
    dashboard.should contain("Disk is at 91%")
    dashboard.should contain(%(data-vm-row="web01"))
    dashboard.should contain("/assets/js/dashboard.js")

    new_page = Hotdish::Web::Controllers::VMsController.new(WebSpec.env).new_page
    new_page.should contain("<title>New VM - Hot Dish</title>")
    new_page.should contain("/assets/js/vms.js")

    Hotdish::Web::Controllers::JobsController.new(WebSpec.env).list.should contain("<title>Jobs - Hot Dish</title>")
    Hotdish::Web::Controllers::ScriptsController.new(WebSpec.env).index.should contain("Guest baseline")
    Hotdish::Web::Controllers::ScriptsController.new(WebSpec.env).form_page(nil).should contain("New startup script")
    Hotdish::Web::Controllers::NetworkController.new(WebSpec.env).page.should contain("Add an IPv4 subnet")
    Hotdish::Web::Controllers::DriftController.new(WebSpec.env).page.should contain("No check has run")
  end
end
