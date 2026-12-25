require "./rigs"
require "amber"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"

describe Hotdish::Web::Controllers::HostsController do
  it "lists hosts with vm counts and connection state for the JSON api" do
    id = SpecSupport.add_remote_host("rack", "ff" * 32, "online")
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.0.1', behind_events = 5 WHERE id = ?", id)
    rows = Hotdish::Web::Presenters::HostInventory.rows
    rows.map(&.name).should eq(["local", "rack"])
    rack = rows.last
    rack.outdated?.should be_true
    rack.vm_count.should eq(0)
    rack.connected.should be_false
    rack.to_json_hash[:behind_events].should eq(5)
    rows.first.local?.should be_true
  end

  it "deletes a host with its history but not the local host data" do
    id = SpecSupport.add_remote_host("rack")
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor) VALUES (?, 'backup', 'x')", id)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (?, 'host', 'cpu', 1, 1, 1)", id)
    Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns) VALUES (?, '10.0.0.0/24', '10.0.0.1', '[]')", id)
    Hotdish.db.writer.exec("INSERT INTO private_networks (host_id, name, cidr) VALUES (?, 'backend', '10.200.1.0/24')", id)
    Hotdish::Hosts::Removal.delete(id)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM private_networks WHERE host_id = ?", id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE id = ?", id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ?", id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts", as: Int64).should eq(1)
  end
end

def host_context(headers : HTTP::Headers = HTTP::Headers{"Host" => "panel.tailnet.ts.net"}) : HTTP::Server::Context
  request = HTTP::Request.new("GET", "/hosts", headers)
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
  context
end

describe "hosts page" do
  it "renders the list with the add form and a remove confirmation per remote host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    html = Hotdish::Web::Controllers::HostsController.new(host_context).index
    html.should contain("Hosts")
    html.should contain("rack")
    html.should contain("/hosts/2/remove")
    html.should contain("csrf-token")
    html.should_not contain("hotdish agent enroll")
  end

  it "shows the exact enroll command once, built from the request host and listen port" do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    token = Hotdish::Remote::Enrollment.create_token("shelf", Hotdish::Audit::Actor.system)
    html = Hotdish::Web::Controllers::HostsController.new(host_context).index(nil, "", token, "shelf")
    html.should contain("hotdish agent enroll #{token} --panel https://panel.tailnet.ts.net:8041")
  end

  it "escapes names" do
    SpecSupport.add_remote_host("<b>x</b>", nil)
    Hotdish::Web::Controllers::HostsController.new(host_context).index.should_not contain("<b>x</b>")
  end

  it "refuses removal of the local host, a wrong confirmation and a host with VMs" do
    remote = Hotdish::Web::Presenters::HostInventory::Row.new(2_i64, "rack", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 0_i64, false, false, false, "")
    local = Hotdish::Web::Presenters::HostInventory::Row.new(1_i64, "local", "local", "online", nil, nil, nil, 0_i64, 3_i64, false, false, false, "")
    busy = Hotdish::Web::Presenters::HostInventory::Row.new(3_i64, "shelf", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 2_i64, false, false, false, "")
    Hotdish::Web::Presenters::HostInventory.removal_error(local, "local").not_nil!.should contain("local host")
    Hotdish::Web::Presenters::HostInventory.removal_error(remote, "nope").not_nil!.should contain("Type rack")
    Hotdish::Web::Presenters::HostInventory.removal_error(busy, "shelf").not_nil!.should contain("2 VMs")
    Hotdish::Web::Presenters::HostInventory.removal_error(remote, "rack").should be_nil
  end
end

def host_tab_context(tab : String, headers : HTTP::Headers = HTTP::Headers{"Host" => "panel.tailnet.ts.net"}) : HTTP::Server::Context
  name, _, query = tab.partition('&')
  request = HTTP::Request.new("GET", "/hosts/1/#{name}#{query.empty? ? "" : "?#{query}"}", headers)
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
  context.request.matched_route.params["tab"] = name
  context
end

describe "host page" do
  it "renders every tab for the local host and a remote host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    Hotdish::Web::Presenters::HostInventory.rows.each do |row|
      Hotdish::Web::Presenters::HostPresenter::TABS.each do |(key, _)|
        html = Hotdish::Web::Controllers::HostsController.new(host_tab_context(key)).host_page(row)
        html.should contain(row.name)
        html.should contain("Host sections")
      end
    end
  end

  it "renders the monitoring tab with presets, a custom range and its chart urls" do
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("charts&range=6h")).host_page(row)
    html.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="6h"))
    html.should contain(%(name="range" value="custom"))
    html.should contain(%(action="/hosts/#{row.id}/charts"))
    html.should contain("range=6h")
    html.should contain(%(data-monitoring="host" data-host-id="#{row.id}" data-range="6h">))
    now = Time.utc.to_unix
    custom = Hotdish::Web::Controllers::HostsController.new(host_tab_context("charts&from=#{now - 7200}&to=#{now - 3600}")).host_page(row)
    custom.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="custom"))
    custom.should contain(%(data-range="custom" data-from="#{now - 7200}" data-to="#{now - 3600}"))
    custom.should contain("from=#{now - 7200}&amp;to=#{now - 3600}")
    bad = Hotdish::Web::Controllers::HostsController.new(host_tab_context("charts&from=#{now}&to=#{now - 600}")).host_page(row)
    bad.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="1h"))
    bad.should contain("The end has to be after the start.")
  end

  it "says the local agent runs inside the panel and shows no connection details" do
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("agent")).host_page(row)
    html.should contain("Runs inside the panel")
    html.should_not contain("mTLS")
    html.should_not contain("Remove host")
    html.should_not contain("Accept new VMs")
  end

  it "shows the remote agent details and the upgrade action, and nothing that moved to Settings" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    row = Hotdish::Web::Presenters::HostInventory.rows.last
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("agent")).host_page(row)
    html.should contain("mTLS")
    html.should contain(">Upgrade agent</button>")
    html.should_not contain(%(action="/hosts/#{row.id}/s3"))
    html.should_not contain(%(action="/hosts/#{row.id}/remove"))
    html.should_not contain(%(action="/hosts/#{row.id}/new-vms"))
  end

  it "puts the new VMs switch, the S3 key and Remove host on the Settings tab, with the settings sections beside them" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    row = Hotdish::Web::Presenters::HostInventory.rows.last
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("settings")).host_page(row)
    html.should contain(%(<a class="nav-link active" href="/hosts/#{row.id}/settings" aria-current="page">Settings</a>))
    html.should contain(%(action="/hosts/#{row.id}/new-vms"))
    html.should contain("Accept new VMs")
    html.should contain(%(action="/hosts/#{row.id}/s3"))
    html.should contain(%(<input type="hidden" name="back" value="host">))
    html.should contain(%(<a class="nav-link active" href="/hosts/#{row.id}/settings" aria-current="page">General</a>))
    html.should contain(%(href="/hosts/#{row.id}/storage">Storage</a>))
    html.should contain(%(href="/hosts/#{row.id}/isos">ISOs</a>))
    html.should contain(%(action="/hosts/#{row.id}/remove"))
    html.should contain(%(src="/assets/js/system.js?v=))
    html.should contain("csrf-token")
    local = Hotdish::Web::Controllers::HostsController.new(host_tab_context("settings")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    local.should contain(%(action="/hosts/1/new-vms"))
    local.should contain("uses the panel's own S3 settings")
    local.should_not contain(%(action="/hosts/1/s3"))
    local.should_not contain("Remove host")
  end

  it "lists jobs about the host on its jobs tab" do
    harden = Hotdish::HostHardening.undo(1_i64, "local", Hotdish::Audit::Actor.new("josh", "203.0.113.9"))
    vm_job = Hotdish::Jobs.enqueue("vm.restart", host_id: 1_i64, actor: "josh", vm_name: "web01") { |_| }
    SpecSupport.eventually(5.seconds) { [harden, vm_job].all? { |id| Hotdish::Jobs.find(id).try(&.finished?) } }
    job = Hotdish::Jobs.find(harden).not_nil!
    job.subject.should eq(Hotdish::Jobs::Subject.new("host", 1_i64, "local"))
    job.source_ip.should eq("203.0.113.9")
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("jobs")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should contain("/jobs/#{harden}")
    html.should contain("from 203.0.113.9")
    html.should_not contain("/jobs/#{vm_job}")
  end

  it "has separate Health and Hardware tabs and Bandwidth folded into Monitoring" do
    Hotdish::Web::Presenters::HostPresenter.tab_keys.should eq(["overview", "health", "charts", "maintenance", "hardware", "ips", "settings"])
    Hotdish::Web::Presenters::VMPresenter.tab_keys.should_not contain("bandwidth")
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("overview")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should_not contain(%(id="hardware"))
    html.should_not contain(%(id="temperatures"))
    html.should_not contain(%(id="interfaces"))
    html.should contain(%(<a class="nav-link" href="/hosts/1/hardware">Hardware</a>))
    hardware = Hotdish::Web::Controllers::HostsController.new(host_tab_context("hardware")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    hardware.should contain(%(<a class="nav-link active" href="/hosts/1/hardware" aria-current="page">Hardware</a>))
    hardware.should contain(%(id="hardware"))
    hardware.should contain(%(id="temperatures"))
    hardware.should_not contain(%(id="interfaces"))
    Hotdish::Web::Presenters::HostPresenter.moved_path(4_i64, "hardware").should be_nil
    Hotdish::Web::Presenters::HostPresenter.moved_path(4_i64, "bandwidth").should eq("/hosts/4/charts#bandwidth")
    Hotdish::Web::Presenters::HostPresenter.moved_path(4_i64, "bandwidth", "2026-11").should eq("/hosts/4/charts?month=2026-11#bandwidth")
    Hotdish::Web::Presenters::VMPresenter.moved_path("web 1", "bandwidth").should eq("/vms/web%201/monitoring#bandwidth")
    Hotdish::Web::Presenters::VMPresenter.moved_path("web1", "bandwidth", "2026-11").should eq("/vms/web1/monitoring?month=2026-11#bandwidth")
    Hotdish::Web::Presenters::VMPresenter.moved_path("web1", "charts").should be_nil
    Hotdish::Web::Presenters::HostPresenter.moved_path(4_i64, "agent").should be_nil
  end

  it "lays out the overview as attention, usage, VMs, then lockdown and addresses" do
    gib = 1024_i64 * 1024 * 1024
    checks = [
      Hotdish::HostTypes::HardeningCheck.new("ssh_key_only", "SSH is key-only", true, "", "harden"),
      Hotdish::HostTypes::HardeningCheck.new("firewall", "Firewall is active", false, "not loaded", "harden"),
      Hotdish::HostTypes::HardeningCheck.new("journald", "journald", true, "", "harden"),
    ]
    Hotdish::HostHardening.store(1_i64, checks)
    Hotdish::HostCache.store_updates(1_i64, Hotdish::HostTypes::PendingUpdates.new(3, 1, true, ["linux-image"]))
    cap = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1800_i64 * gib, 1120_i64 * gib, 1100_i64 * gib, 131072_i64, 0_i64, 48, 0, 100_i64 * gib)
    Hotdish::Monitoring.store.store_capacity(1_i64, cap, Time.utc.to_unix)
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.10-12", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"}
    Hotdish::Web::Controllers::HostNetworkingController.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("overview")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should contain("2 of 3 checks pass")
    html.should contain(%(href="/hosts/1/security">Review</a>))
    html.should contain("Updates waiting on a reboot")
    html.should contain(%(href="/hosts/1/updates#reboot">Plan a reboot</a>))
    html.should contain(%(<span class="small text-warning-emphasis">reboot due</span>))
    html.should contain(%(href="/hosts/1/charts">Storage</a>))
    html.should contain("680 GB of 1.8 TB")
    html.should contain("0 of 3 IPv4 in use")
    html.should contain(%(href="/system/network?host=1">Manage</a>))
    html.should contain(">VMs on this host <")
    html.should contain(%(<th class="text-end text-body-secondary">Memory used</th>))
    html.should contain(%(Network out</th>))
    html.should contain("Up for")
    html.should contain("Hot Dish</dt>")
    html.should contain(%(data-host="1"))
    ["Right now", "What the VMs use", "Where the memory goes", "VM health", "Promised to VM disks", ">Lockdown</h2>"].each { |gone| html.should_not contain(gone) }
    html.index!("Needs attention").should be < html.index!(%(aria-label="Usage"))
    html.index!(%(aria-label="Usage")).should be < html.index!(">VMs on this host <")
    html.index!(">VMs on this host <").should be < html.index!("checks pass")
  end

  it "puts outside VMs and a stopped libvirtd in Needs attention" do
    row = Hotdish::Web::Presenters::HostInventory::Row.new(2_i64, "rack", "remote", "online", Hotdish::VERSION, "amd64", nil, 0_i64, 0_i64, true, false, false, "")
    items = Hotdish::Web::Presenters::HostPresenter.attention(row, 3, true)
    items.map(&.title).should eq(["libvirtd isn't running", "3 VMs on rack aren't in Hot Dish yet"])
    items[1].path.should eq("/hosts/2/bring-in")
    items[1].label.should eq("Bring them in")
    items[0].path.should eq("/hosts/2/terminal")
    Hotdish::Web::Presenters::HostPresenter.attention(row, 1).map(&.title).should eq(["1 VM on rack isn't in Hot Dish yet"])
  end

  it "notes VM health problems in the state cell only when something is wrong" do
    health = Hotdish::Web::Presenters::HostVmHealth
    presenter = Hotdish::Web::Presenters::HostPresenter
    presenter.health_note(health.new("web01", "running", "running", "online", "online")).should be_nil
    presenter.health_note(health.new("web01", "running", "running", "offline", "unknown")).should eq("Guest agent not answering")
    presenter.health_note(health.new("web01", "running", "running", "offline", "offline")).should eq("Guest agent not answering, off Tailscale")
    presenter.health_note(health.new("web01", "stopped", "offline", "offline", "offline")).should be_nil
    presenter.health_note(nil).should be_nil
  end

  it "shows the cpu model, system and a waiting kernel from the host's reported facts" do
    gib = 1024_i64 * 1024 * 1024
    cap = Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", 1800_i64 * gib, 1120_i64 * gib, 0_i64, 131072_i64, 0_i64, 48, 0, 100_i64 * gib,
      cpu_model: "AMD EPYC 7443P 24-Core Processor", os_name: "Ubuntu 24.04.1 LTS", kernel_running: "6.8.0-45-generic", kernel_installed: "6.8.0-49-generic")
    Hotdish::Monitoring::Sampler.store_facts(1_i64, cap)
    Hotdish::HostHardening.store(1_i64, [Hotdish::HostTypes::HardeningCheck.new("ssh_key_only", "SSH is key-only", true, "", "harden")])
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    row.cpu_model.should eq("AMD EPYC 7443P 24-Core Processor")
    row.kernel_installed.should eq("6.8.0-49-generic")
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("overview")).host_page(row)
    html.should contain("Ubuntu 24.04, kernel 6.8")
    html.should contain("Kernel update waiting on a reboot")
    html.should contain("6.8.0-49 installed, running 6.8.0-45")
    html.should contain(%(href="/hosts/1/updates#reboot">Plan a reboot</a>))
    html.should contain(%(<span class="small text-warning-emphasis">reboot due</span>))
    html.should contain(%(class="dropdown-item" href="#{Hotdish::Web::Presenters::HostPresenter.path(1_i64, "maintenance")}">Maintenance</a>))
    html.should contain(%(href="/vms/new?host=1">New VM here</a>))
    Hotdish::Monitoring::Sampler.store_facts(1_i64, Hotdish::HostTypes::Capacity.new("/x", 1_i64, 1_i64, 0_i64, 1_i64, 0_i64, 1, 0, 1_i64))
    Hotdish::Web::Presenters::HostInventory.rows.first.os_name.should eq("Ubuntu 24.04.1 LTS")
  end

  it "shows the hardware the agent reported on the Hardware tab, and says when it hasn't" do
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("hardware")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should contain(%(<section class="mb-5" id="hardware">))
    html.should contain("Not reported yet.")
    gib = 1024_i64 * 1024 * 1024
    hardware = Hotdish::HostTypes::Hardware.new(
      cpu_model: "AMD EPYC 7443P 24-Core Processor", sockets: 1, cores: 24, threads: 48, max_mhz: 4035.0, virtualization: true,
      sys_vendor: "Supermicro", product_name: "AS -1114S-WN10RT", board_name: "H12SSW-NTR",
      memory_total_bytes: 128_i64 * gib, dimm_count: 8, memory_type: "DDR4", memory_speed_mts: 3200, ecc: true,
      disks: [Hotdish::HostTypes::HardwareDisk.new("nvme0n1", "SAMSUNG MZQL21T9HCJR", 1_920_383_410_176_i64, false, true)],
      nics: [Hotdish::HostTypes::HardwareNic.new("eno1", "3c:ec:ef:12:34:56", 10000, "ixgbe", true)],
      gpus: [Hotdish::HostTypes::HardwareGpu.new("0000:c4:00.0", "1a03", "2000", "ASPEED Technology, Inc. ASPEED Graphics Family")])
    Hotdish::Monitoring::Sampler.store_hardware(1_i64, hardware)
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("hardware")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should contain("AMD EPYC 7443P, 1 socket, 24 cores, 48 threads, up to 4.0 GHz, virtualization on")
    html.should contain("128 GB, 8 x DDR4-3200 ECC")
    html.should contain("Supermicro AS -1114S-WN10RT, board H12SSW-NTR")
    html.should contain(%(<td class="font-monospace">nvme0n1</td>))
    html.should contain("NVMe SSD")
    html.should contain("10 Gb/s")
    html.should contain("ASPEED Technology, Inc. ASPEED Graphics Family")
    html.should contain(%(id="temperatures"))
  end

  it "words hardware facts" do
    presenter = Hotdish::Web::Presenters::HardwarePresenter
    hw = Hotdish::HostTypes::Hardware.new(cpu_model: "Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz", sockets: 2, cores: 64, threads: 128, base_mhz: 2000.0, virtualization: false, memory_total_bytes: 64_i64 * 1024 * 1024 * 1024, ecc: false)
    presenter.cpu_text(hw).should eq("Intel Xeon Gold 6338, 2 sockets, 64 cores, 128 threads, 2.0 GHz, virtualization off")
    presenter.memory_text(hw).should eq("64 GB, no ECC")
    presenter.machine_text(hw).should be_nil
    presenter.cpu_text(Hotdish::HostTypes::Hardware.new).should be_nil
    presenter.disk_type(Hotdish::HostTypes::HardwareDisk.new("sdb", rotational: false)).should eq("SSD")
    presenter.disk_type(Hotdish::HostTypes::HardwareDisk.new("sdc")).should eq("-")
    presenter.speed_text(Hotdish::HostTypes::HardwareNic.new("eno1", speed_mbps: 2500)).should eq("2.5 Gb/s")
    presenter.speed_text(Hotdish::HostTypes::HardwareNic.new("eno1", speed_mbps: 100)).should eq("100 Mb/s")
    presenter.speed_text(Hotdish::HostTypes::HardwareNic.new("eno2", up: false)).should eq("Down")
    presenter.gpu_text(Hotdish::HostTypes::HardwareGpu.new("0000:01:00.0", "10de", "2204")).should eq("10de:2204")
    Hotdish::HostTypes::Hardware.from_json(%({"cpu_model":"x"})).disks.should be_empty
  end

  it "shortens cpu, system and kernel names" do
    presenter = Hotdish::Web::Presenters::HostPresenter
    presenter.cpu_name("AMD EPYC 7443P 24-Core Processor").should eq("EPYC 7443P")
    presenter.cpu_name("Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz").should eq("Xeon Gold 6338")
    presenter.cpu_name("AMD Ryzen 9 7950X 16-Core Processor").should eq("Ryzen 9 7950X")
    presenter.cpu_name(nil).should be_nil
    presenter.hardware_text("AMD EPYC 7443P 24-Core Processor", 48, 128_i64 * 1024 * 1024 * 1024).should eq("EPYC 7443P, 128 GB RAM")
    presenter.hardware_text(nil, 48, 128_i64 * 1024 * 1024 * 1024).should eq("48 CPU threads, 128 GB RAM")
    presenter.hardware_text(nil, 80, 540_672_000_000_i64).should eq("80 CPU threads, 504 GB RAM")
    presenter.hardware_text("Intel(R) Xeon(R) Gold 6230 CPU @ 2.10GHz", 80, 549_755_813_888_i64, 2).should eq("2 x Xeon Gold 6230, 512 GB RAM")
    presenter.hardware_text(nil, nil, nil).should be_nil
    presenter.os_text("Debian GNU/Linux 12 (bookworm)").should eq("Debian 12")
    presenter.os_text("Ubuntu 24.04.1 LTS").should eq("Ubuntu 24.04")
    presenter.system_text("Ubuntu 24.04.1 LTS", "6.8.0-45-generic", "amd64").should eq("Ubuntu 24.04, kernel 6.8")
    presenter.system_text(nil, nil, "amd64").should eq("amd64")
    presenter.system_text(nil, nil, nil).should eq("-")
    presenter.kernel_waiting("6.8.0-49-generic", "6.8.0-45-generic").should eq("6.8.0-49 installed, running 6.8.0-45")
    presenter.kernel_waiting("6.8.0-45-generic", "6.8.0-45-generic").should be_nil
    presenter.kernel_waiting("6.8.0-40-generic", "6.8.0-45-generic").should be_nil
    presenter.kernel_waiting(nil, "6.8.0-45-generic").should be_nil
  end

  it "summarises address ranges with IPv6 after IPv4" do
    summary = Hotdish::Web::Presenters::AddressSummary.new(14, 43, ["203.0.113.16/28", "198.51.100.0/27"], ["2001:db8:1f::/64"])
    Hotdish::Web::Presenters::HostPresenter.ranges_text(summary).should eq("203.0.113.16/28 and 198.51.100.0/27, plus 2001:db8:1f::/64")
  end

  it "keeps the lockdown list short and puts what needs work last" do
    checks = %w[ssh_key_only ssh_tailscale_only firewall sysctl chrony journald libvirt_guests].map { |key| Hotdish::HostTypes::HardeningCheck.new(key, key, key != "chrony", "", "harden") }
    lockdown = Hotdish::Web::Presenters::HostPresenter.lockdown(checks, nil, false)
    lockdown.rows.size.should eq(5)
    lockdown.rows.first.title.should eq("SSH only takes keys")
    lockdown.rows.last.ok.should be_false
    lockdown.rows.last.title.should eq("Clock sync is left alone")
    lockdown.passing.should eq(2)
    lockdown.passed.should eq(6)
    lockdown.total.should eq(7)
  end

  it "splits Maintenance into security, updates, agent and jobs sections" do
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    expected = {
      "maintenance" => {"security", ["security", "hardening-choices"]},
      "security"    => {"security", ["security", "hardening-choices"]},
      "updates"     => {"updates", ["updates", "reboot"]},
      "agent"       => {"agent", ["agent"]},
      "jobs"        => {"jobs", ["jobs"]},
    }
    all_ids = ["security", "hardening-choices", "updates", "reboot", "agent", "jobs"]
    expected.each do |key, (section, ids)|
      html = Hotdish::Web::Controllers::HostsController.new(host_tab_context(key)).host_page(row)
      html.should contain(%(<a class="nav-link active" href="/hosts/1/security" aria-current="page">Maintenance</a>))
      html.should contain(%(<a class="nav-link active" href="/hosts/1/#{section}" aria-current="page">))
      ["security", "updates", "agent", "jobs"].each { |item| html.should contain(%(href="/hosts/1/#{item}")) }
      ids.each { |id| html.should contain(%(id="#{id}")) }
      (all_ids - ids).each { |id| html.should_not contain(%(id="#{id}")) }
    end
    Hotdish::Web::Controllers::HostsController.new(host_tab_context("updates")).host_page(row).should contain(%(id="modal_reboot"))
    ["security", "updates"].each do |key|
      Hotdish::Web::Controllers::HostsController.new(host_tab_context(key)).host_page(row).should contain(%(src="/assets/js/hosts.js?v=))
    end
    Hotdish::Web::Presenters::HostPresenter.group("storage").should eq("settings")
    Hotdish::Web::Presenters::HostPresenter.group("isos").should eq("settings")
    ["maintenance", "security", "updates", "agent", "jobs"].each { |key| Hotdish::Web::Presenters::HostPresenter.group(key).should eq("maintenance") }
    Hotdish::Web::Presenters::HostPresenter.group("ips").should eq("ips")
  end

  it "keeps the storage and ISO pages under Settings" do
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    ["storage", "isos"].each do |key|
      html = Hotdish::Web::Controllers::HostsController.new(host_tab_context(key)).host_page(row)
      html.should contain(%(<a class="nav-link active" href="/hosts/1/settings" aria-current="page">Settings</a>))
      html.should contain(%(<a class="nav-link active" href="/hosts/1/#{key}" aria-current="page">))
    end
  end

  it "lists what needs attention on a host from its flags" do
    row = ->(version : String?, hardening : Bool, blocked : Bool, connected : Bool) do
      Hotdish::Web::Presenters::HostInventory::Row.new(2_i64, "rack", "remote", "online", version, "amd64", nil, 0_i64, 0_i64, connected, false, false, "", needs_hardening: hardening, choices_blocked: blocked)
    end
    Hotdish::Web::Presenters::HostPresenter.attention(row.call(Hotdish::VERSION, false, false, true)).should be_empty
    items = Hotdish::Web::Presenters::HostPresenter.attention(row.call("0.1.0", true, true, true))
    items.map(&.title).should eq(["Not hardened", "Agent 0.1.0 is older than the panel"])
    items.map(&.action).should eq(["link", "upgrade"])
    items[0].path.should eq("/hosts/2/security")
    items[1].detail.should contain("hardening choices")
    Hotdish::Web::Presenters::HostPresenter.attention(row.call("0.1.0", false, false, false)).map(&.action).should eq(["none"])
  end

  it "groups temperature sensors by chip and strips the chip from each label" do
    sensors = [
      Hotdish::HostTypes::Temperature.new("coretemp Core 0", 33.0, "coretemp"),
      Hotdish::HostTypes::Temperature.new("coretemp Core 1", 46.04, "coretemp"),
      Hotdish::HostTypes::Temperature.new("pch_lewisburg temp1", 42.0),
    ]
    chips = Hotdish::Web::Presenters::HostPresenter.temperature_chips(sensors)
    chips.map(&.name).should eq(["coretemp", "pch_lewisburg"])
    chips[0].sensors.map(&.[0]).should eq(["Core 0", "Core 1"])
    chips[0].hottest.should eq(46.04)
    chips[1].sensors.should eq([{"temp1", 42.0}])
  end

  it "shows the host's addresses read-only on its Network tab, with interfaces and a link to manage them" do
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.10-12", "gateway" => "203.0.113.1", "dns" => "1.1.1.1", "vlan" => "120"}
    id = Hotdish::Web::Controllers::HostNetworkingController.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.vlan.should eq(120)
    Hotdish::VMs::IpPool.add_ipv6_block(1_i64, "2001:db8:5:6::/64", "fe80::1", ["2606:4700:4700::1111"], false, Hotdish::Audit::Actor.system)
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("ips")).host_page(Hotdish::Web::Presenters::HostInventory.rows.first)
    html.should contain("203.0.113.10")
    html.should contain("203.0.113.12")
    html.should contain("VLAN 120")
    html.should contain("3 free of 3")
    html.should contain(">Show addresses</button>")
    html.should contain("2001:db8:5:6::/64")
    html.should contain(%(id="interfaces"))
    html.should contain(%(href="/system/network?host=1">Manage IP addresses</a>))
    html.should_not contain(%(action="/hosts/1/ips"))
    html.should_not match(%r{action="/hosts/1/ips/\d+/remove"})
    html.should_not contain(%(action="/system/network/ipv6"))
    html.should_not contain("<textarea")
  end

  it "refuses a bad vlan on the old host route" do
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.30", "gateway" => "203.0.113.1", "dns" => "1.1.1.1", "vlan" => "5000"}
    expect_raises(Hotdish::VMs::ValidationError, /1 to 4094/) { Hotdish::Web::Controllers::HostNetworkingController.create_pool(1_i64, fields, Hotdish::Audit::Actor.system) }
    Hotdish::VMs::IpPool.subnets(1_i64).should be_empty
  end

  it "refuses to remove an address that belongs to another host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.20-22", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"}
    Hotdish::Web::Controllers::HostNetworkingController.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    id = Hotdish.db.reader.query_one("SELECT id FROM ips LIMIT 1", as: Int64)
    other = Hotdish::Web::Presenters::HostInventory.rows.last
    expect_raises(Hotdish::VMs::NotFoundError) { Hotdish::VMs::IpPool.remove_address(other.id, other.name, id, Hotdish::Audit::Actor.system) }
    local = Hotdish::Web::Presenters::HostInventory.rows.first
    Hotdish::VMs::IpPool.remove_address(local.id, local.name, id, Hotdish::Audit::Actor.system)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE id = ?", id, as: Int64).should eq(0)
  end
end

describe "tailscale ssh switch" do
  it "shows the switch on the security tab" do
    row = Hotdish::Web::Presenters::HostInventory.rows.first
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("security")).host_page(row)
    html.should contain("Tailscale SSH")
  end
end

describe "the outdated agent badge" do
  it "compares with the panel's own version, and keeps too old for agents below the minimum" do
    Hotdish::Remote.behind_panel?("0.1.0", "0.1.22").should be_true
    Hotdish::Remote.behind_panel?("0.1.22", "0.1.22").should be_false
    Hotdish::Remote.behind_panel?("v0.2.0", "0.1.22").should be_false
    Hotdish::Remote.behind_panel?(nil).should be_false
    Hotdish::Remote.behind_panel?("").should be_false
    id = SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.0.1' WHERE id = ?", id)
    old = Hotdish::Web::Presenters::HostInventory.rows.last
    old.too_old?.should be_true
    old.outdated?.should be_true
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.0' WHERE id = ?", id)
    behind = Hotdish::Web::Presenters::HostInventory.rows.last
    behind.too_old?.should be_false
    behind.behind_panel?.should eq(Hotdish::Remote.behind_panel?("0.1.0"))
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ? WHERE id = ?", Hotdish::VERSION, id)
    current = Hotdish::Web::Presenters::HostInventory.rows.last
    current.outdated?.should be_false
    Hotdish::Web::Presenters::HostInventory.rows.first.outdated?.should be_false
  end

  it "shows Older than the panel with an Update button for a connected host" do
    rig = MtlsRig.new
    begin
      rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish::Remote::Controller.registry.remote?(rig.host_id).try(&.online?) }
      Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.0' WHERE id = ?", rig.host_id)
      html = Hotdish::Web::Controllers::HostsController.new(host_context).index
      html.should contain(%(<a class="text-warning-emphasis" href="/hosts/#{rig.host_id}/agent">Behind the panel</a>))
      html.should contain(%(action="/hosts/#{rig.host_id}/upgrade"))
      html.scan(%(action="/hosts/#{rig.host_id}/upgrade")).size.should eq(1)
      html.scan(">Upgrade agent</button>").size.should eq(1)
      html.should_not contain("btn-link")
      row = Hotdish::Web::Presenters::HostInventory.rows.find { |entry| entry.id == rig.host_id }.not_nil!
      agent = Hotdish::Web::Controllers::HostsController.new(host_tab_context("agent")).host_page(row)
      agent.should contain("Behind the panel")
      agent.scan(%(action="/hosts/#{rig.host_id}/upgrade")).size.should eq(2)
      Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ? WHERE id = ?", Hotdish::VERSION, rig.host_id)
      Hotdish::Web::Controllers::HostsController.new(host_context).index.should_not contain("Behind the panel")
    ensure
      rig.finish
    end
  end
end

describe "move the panel page" do
  it "shows the form, and the result with a repoint command for servers that weren't told" do
    html = Hotdish::Web::Controllers::HostMovesController.new(host_context).move_page
    html.should contain("New address for hosts")
    html.should contain("Tell hosts")
    SpecSupport.add_remote_host("shelf")
    url, outcomes = Hotdish::Remote::Move.run("203.0.113.10", Hotdish::Audit::Actor.new("josh"))
    html = Hotdish::Web::Controllers::HostMovesController.new(host_context).move_page(nil, "203.0.113.10", url, outcomes)
    html.should contain("Not connected")
    html.should contain("sudo hotdish agent repoint https://203.0.113.10:8041")
    Hotdish::Web::Controllers::HostsController.new(host_context).index.should contain(%(href="/hosts/move"))
  end
end

describe "hardware tab when the agent hasn't sent hardware" do
  it "only offers an upgrade when the agent is behind the panel" do
    host_tab_context("overview")
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, agent_version) VALUES (7, 'rack', 'remote', 'online', ?)", Hotdish::VERSION)
    row = Hotdish::Web::Presenters::HostInventory.rows.find!(&.id.==(7_i64))
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("hardware")).host_page(row)
    html.should contain("doesn't send this yet")
    html.should_not contain("Upgrade the agent")
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.0' WHERE id = 7")
    row = Hotdish::Web::Presenters::HostInventory.rows.find!(&.id.==(7_i64))
    html = Hotdish::Web::Controllers::HostsController.new(host_tab_context("hardware")).host_page(row)
    html.should contain("older than the panel")
    html.should contain("Upgrade the agent")
  end
end
