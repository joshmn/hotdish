require "./rigs"
require "kemal"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/routes/hosts"

describe Hotdish::Web::Routes::Hosts do
  it "lists hosts with vm counts and connection state for the JSON api" do
    id = SpecSupport.add_remote_host("rack", "ff" * 32, "online")
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.0.1', behind_events = 5 WHERE id = ?", id)
    rows = Hotdish::Web::Routes::Hosts.rows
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
    Hotdish::Web::Routes::Hosts.delete_host(id)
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
  context.current_user = Hotdish::Web::CurrentUser.new(1_i64, "josh", nil, "csrf-token", true)
  context
end

describe "hosts page" do
  it "renders the list with the add form and a remove confirmation per remote host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    html = Hotdish::Web::Routes::Hosts.page(host_context)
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
    html = Hotdish::Web::Routes::Hosts.page(host_context, nil, "", token, "shelf")
    html.should contain("hotdish agent enroll #{token} --panel https://panel.tailnet.ts.net:8041")
  end

  it "escapes names" do
    SpecSupport.add_remote_host("<b>x</b>", nil)
    Hotdish::Web::Routes::Hosts.page(host_context).should_not contain("<b>x</b>")
  end

  it "refuses removal of the local host, a wrong confirmation and a host with VMs" do
    remote = Hotdish::Web::Routes::Hosts::Row.new(2_i64, "rack", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 0_i64, false, false, false, "")
    local = Hotdish::Web::Routes::Hosts::Row.new(1_i64, "local", "local", "online", nil, nil, nil, 0_i64, 3_i64, false, false, false, "")
    busy = Hotdish::Web::Routes::Hosts::Row.new(3_i64, "shelf", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 2_i64, false, false, false, "")
    Hotdish::Web::Routes::Hosts.removal_error(local, "local").not_nil!.should contain("local host")
    Hotdish::Web::Routes::Hosts.removal_error(remote, "nope").not_nil!.should contain("Type rack")
    Hotdish::Web::Routes::Hosts.removal_error(busy, "shelf").not_nil!.should contain("2 VMs")
    Hotdish::Web::Routes::Hosts.removal_error(remote, "rack").should be_nil
  end
end

def host_tab_context(tab : String, headers : HTTP::Headers = HTTP::Headers{"Host" => "panel.tailnet.ts.net"}) : HTTP::Server::Context
  name, _, query = tab.partition('&')
  request = HTTP::Request.new("GET", "/hosts/1/#{name}#{query.empty? ? "" : "?#{query}"}", headers)
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Web::CurrentUser.new(1_i64, "josh", nil, "csrf-token", true)
  context.params.url["tab"] = name
  context
end

describe "host page" do
  it "renders every tab for the local host and a remote host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    Hotdish::Web::Routes::Hosts.rows.each do |row|
      Hotdish::Web::HostPresenter::TABS.each do |(key, _)|
        html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context(key), row)
        html.should contain(row.name)
        html.should contain("Host sections")
      end
    end
  end

  it "renders the monitoring tab with presets, a custom range and its chart urls" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("charts&range=6h"), row)
    html.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="6h"))
    html.should contain(%(name="range" value="custom"))
    html.should contain(%(action="/hosts/#{row.id}/charts"))
    html.should contain("range=6h")
    html.should contain(%(data-monitoring="host" data-host-id="#{row.id}" data-range="6h">))
    now = Time.utc.to_unix
    custom = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("charts&from=#{now - 7200}&to=#{now - 3600}"), row)
    custom.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="custom"))
    custom.should contain(%(data-range="custom" data-from="#{now - 7200}" data-to="#{now - 3600}"))
    custom.should contain("from=#{now - 7200}&amp;to=#{now - 3600}")
    bad = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("charts&from=#{now}&to=#{now - 600}"), row)
    bad.should contain(%(class="btn btn-sm btn-outline-secondary active" type="submit" name="range" value="1h"))
    bad.should contain("The end has to be after the start.")
  end

  it "says the local agent runs inside the panel and shows no connection details" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("agent"), row)
    html.should contain("Runs inside the panel")
    html.should_not contain("mTLS")
    html.should_not contain("Remove host")
    html.should_not contain("Accept new VMs")
  end

  it "shows the remote agent details and the upgrade action, and nothing that moved to Settings" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    row = Hotdish::Web::Routes::Hosts.rows.last
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("agent"), row)
    html.should contain("mTLS")
    html.should contain(">Upgrade agent</button>")
    html.should_not contain(%(action="/hosts/#{row.id}/s3"))
    html.should_not contain(%(action="/hosts/#{row.id}/remove"))
    html.should_not contain(%(action="/hosts/#{row.id}/new-vms"))
  end

  it "puts the new VMs switch, the S3 key and Remove host on the Settings tab, with the settings sections beside them" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    row = Hotdish::Web::Routes::Hosts.rows.last
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("settings"), row)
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
    local = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("settings"), Hotdish::Web::Routes::Hosts.rows.first)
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
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("jobs"), Hotdish::Web::Routes::Hosts.rows.first)
    html.should contain("/jobs/#{harden}")
    html.should contain("from 203.0.113.9")
    html.should_not contain("/jobs/#{vm_job}")
  end

  it "has five tabs with Hardware folded into Overview and Bandwidth into Monitoring" do
    Hotdish::Web::HostPresenter.tab_keys.should eq(["overview", "charts", "maintenance", "ips", "settings"])
    Hotdish::Web::VMPresenter.tab_keys.should_not contain("bandwidth")
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("overview"), Hotdish::Web::Routes::Hosts.rows.first)
    html.should contain(%(id="hardware"))
    html.should contain("Temperatures")
    html.should contain("Network interfaces")
    html.should_not contain("/hosts/1/hardware")
    Hotdish::Web::HostPresenter.moved_path(4_i64, "hardware").should eq("/hosts/4#hardware")
    Hotdish::Web::HostPresenter.moved_path(4_i64, "bandwidth").should eq("/hosts/4/charts#bandwidth")
    Hotdish::Web::HostPresenter.moved_path(4_i64, "bandwidth", "2026-11").should eq("/hosts/4/charts?month=2026-11#bandwidth")
    Hotdish::Web::HostPresenter.moved_path(4_i64, "hardware", "2026-11").should eq("/hosts/4#hardware")
    Hotdish::Web::VMPresenter.moved_path("web 1", "bandwidth").should eq("/vms/web%201/monitoring#bandwidth")
    Hotdish::Web::VMPresenter.moved_path("web1", "bandwidth", "2026-11").should eq("/vms/web1/monitoring?month=2026-11#bandwidth")
    Hotdish::Web::VMPresenter.moved_path("web1", "charts").should be_nil
    Hotdish::Web::HostPresenter.moved_path(4_i64, "agent").should be_nil
  end

  it "splits Maintenance into security, updates, agent and jobs sections" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    expected = {
      "maintenance" => {"security", ["security", "hardening-choices"]},
      "security"    => {"security", ["security", "hardening-choices"]},
      "updates"     => {"updates", ["updates", "reboot"]},
      "agent"       => {"agent", ["agent"]},
      "jobs"        => {"jobs", ["jobs"]},
    }
    all_ids = ["security", "hardening-choices", "updates", "reboot", "agent", "jobs"]
    expected.each do |key, (section, ids)|
      html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context(key), row)
      html.should contain(%(<a class="nav-link active" href="/hosts/1/security" aria-current="page">Maintenance</a>))
      html.should contain(%(<a class="nav-link active" href="/hosts/1/#{section}" aria-current="page">))
      ["security", "updates", "agent", "jobs"].each { |item| html.should contain(%(href="/hosts/1/#{item}")) }
      ids.each { |id| html.should contain(%(id="#{id}")) }
      (all_ids - ids).each { |id| html.should_not contain(%(id="#{id}")) }
    end
    Hotdish::Web::Routes::Hosts.host_page(host_tab_context("updates"), row).should contain(%(id="modal_reboot"))
    ["security", "updates"].each do |key|
      Hotdish::Web::Routes::Hosts.host_page(host_tab_context(key), row).should contain(%(src="/assets/js/hosts.js?v=))
    end
    Hotdish::Web::HostPresenter.group("storage").should eq("settings")
    Hotdish::Web::HostPresenter.group("isos").should eq("settings")
    ["maintenance", "security", "updates", "agent", "jobs"].each { |key| Hotdish::Web::HostPresenter.group(key).should eq("maintenance") }
    Hotdish::Web::HostPresenter.group("ips").should eq("ips")
  end

  it "keeps the storage and ISO pages under Settings" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    ["storage", "isos"].each do |key|
      html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context(key), row)
      html.should contain(%(<a class="nav-link active" href="/hosts/1/settings" aria-current="page">Settings</a>))
      html.should contain(%(<a class="nav-link active" href="/hosts/1/#{key}" aria-current="page">))
    end
  end

  it "lists what needs attention on a host from its flags" do
    row = ->(version : String?, hardening : Bool, blocked : Bool, connected : Bool) do
      Hotdish::Web::Routes::Hosts::Row.new(2_i64, "rack", "remote", "online", version, "amd64", nil, 0_i64, 0_i64, connected, false, false, "", needs_hardening: hardening, choices_blocked: blocked)
    end
    Hotdish::Web::HostPresenter.attention(row.call(Hotdish::VERSION, false, false, true)).should be_empty
    items = Hotdish::Web::HostPresenter.attention(row.call("0.1.0", true, true, true))
    items.map(&.title).should eq(["Not hardened", "Agent 0.1.0 is older than the panel"])
    items.map(&.action).should eq(["link", "upgrade"])
    items[0].path.should eq("/hosts/2/security")
    items[1].detail.should contain("hardening choices")
    Hotdish::Web::HostPresenter.attention(row.call("0.1.0", false, false, false)).map(&.action).should eq(["none"])
  end

  it "groups temperature sensors by chip and strips the chip from each label" do
    sensors = [
      Hotdish::HostTypes::Temperature.new("coretemp Core 0", 33.0, "coretemp"),
      Hotdish::HostTypes::Temperature.new("coretemp Core 1", 46.04, "coretemp"),
      Hotdish::HostTypes::Temperature.new("pch_lewisburg temp1", 42.0),
    ]
    chips = Hotdish::Web::HostPresenter.temperature_chips(sensors)
    chips.map(&.name).should eq(["coretemp", "pch_lewisburg"])
    chips[0].sensors.map(&.[0]).should eq(["Core 0", "Core 1"])
    chips[0].hottest.should eq(46.04)
    chips[1].sensors.should eq([{"temp1", 42.0}])
  end

  it "adds an address pool from pasted text and lists it with a remove button for free addresses" do
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.10-12", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"}
    Hotdish::Web::Routes::Hosts.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    row = Hotdish::Web::Routes::Hosts.rows.first
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("ips"), row)
    html.should contain("203.0.113.10")
    html.should contain("203.0.113.12")
    html.should match(%r{action="/hosts/1/ips/\d+/remove"})
    html.should contain(%(action="/hosts/1/ips"))
    html.should contain("This provider gives each IP its own MAC address")
  end

  it "adds a pool on a vlan and shows the vlan in the list" do
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.30-31", "gateway" => "203.0.113.1", "dns" => "1.1.1.1", "vlan" => "120"}
    id = Hotdish::Web::Routes::Hosts.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    Hotdish::VMs::IpPool.find_subnet?(id).not_nil!.vlan.should eq(120)
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("ips"), Hotdish::Web::Routes::Hosts.rows.first)
    html.should contain("VLAN 120")
    html.should contain(%(name="vlan"))
    html.should contain("Only fill this in if your provider gave you a VLAN ID.")
  end

  it "refuses a bad vlan and keeps it in the form" do
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.30", "gateway" => "203.0.113.1", "dns" => "1.1.1.1", "vlan" => "5000"}
    expect_raises(Hotdish::VMs::ValidationError, /1 to 4094/) { Hotdish::Web::Routes::Hosts.create_pool(1_i64, fields, Hotdish::Audit::Actor.system) }
    Hotdish::VMs::IpPool.subnets(1_i64).should be_empty
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("ips"), Hotdish::Web::Routes::Hosts.rows.first, "A VLAN ID is a number from 1 to 4094.", Hotdish::Web::HostIpForm.from_fields(fields))
    html.should contain(%(value="5000"))
  end

  it "keeps what was typed and shows the plain error when the pool is refused" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    fields = Hotdish::Web::Params::Fields{"addresses" => "<b>nope</b>", "gateway" => "203.0.113.1"}
    error = begin
      Hotdish::Web::Routes::Hosts.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
      nil
    rescue exception : Hotdish::VMs::Error
      Hotdish::Web::VMPresenter.sentence(exception.message)
    end
    error.should_not be_nil
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("ips"), row, error, Hotdish::Web::HostIpForm.from_fields(fields))
    html.should contain(Hotdish::Web::VMPresenter.sentence(error))
    html.should_not contain("<b>nope</b>")
    html.should contain("&lt;b&gt;nope&lt;/b&gt;")
  end

  it "refuses to remove an address that belongs to another host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    fields = Hotdish::Web::Params::Fields{"addresses" => "203.0.113.20-22", "gateway" => "203.0.113.1", "dns" => "1.1.1.1"}
    Hotdish::Web::Routes::Hosts.create_pool(1_i64, fields, Hotdish::Audit::Actor.system)
    id = Hotdish.db.reader.query_one("SELECT id FROM ips LIMIT 1", as: Int64)
    other = Hotdish::Web::Routes::Hosts.rows.last
    expect_raises(Hotdish::VMs::NotFoundError) { Hotdish::Web::Routes::Hosts.remove_address(other, id, Hotdish::Audit::Actor.system) }
    local = Hotdish::Web::Routes::Hosts.rows.first
    Hotdish::Web::Routes::Hosts.remove_address(local, id, Hotdish::Audit::Actor.system)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE id = ?", id, as: Int64).should eq(0)
  end
end

describe "tailscale ssh switch" do
  it "shows the switch on the security tab" do
    row = Hotdish::Web::Routes::Hosts.rows.first
    html = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("security"), row)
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
    old = Hotdish::Web::Routes::Hosts.rows.last
    old.too_old?.should be_true
    old.outdated?.should be_true
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.0' WHERE id = ?", id)
    behind = Hotdish::Web::Routes::Hosts.rows.last
    behind.too_old?.should be_false
    behind.behind_panel?.should eq(Hotdish::Remote.behind_panel?("0.1.0"))
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ? WHERE id = ?", Hotdish::VERSION, id)
    current = Hotdish::Web::Routes::Hosts.rows.last
    current.outdated?.should be_false
    Hotdish::Web::Routes::Hosts.rows.first.outdated?.should be_false
  end

  it "shows Older than the panel with an Update button for a connected host" do
    rig = MtlsRig.new
    begin
      rig.start_agent
      SpecSupport.eventually(10.seconds) { Hotdish::Remote::Controller.registry.remote?(rig.host_id).try(&.online?) }
      Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.0' WHERE id = ?", rig.host_id)
      html = Hotdish::Web::Routes::Hosts.page(host_context)
      html.should contain(%(<a class="text-warning-emphasis" href="/hosts/#{rig.host_id}/agent">Behind the panel</a>))
      html.should contain(%(action="/hosts/#{rig.host_id}/upgrade"))
      html.scan(%(action="/hosts/#{rig.host_id}/upgrade")).size.should eq(1)
      html.scan(">Upgrade agent</button>").size.should eq(1)
      html.should_not contain("btn-link")
      row = Hotdish::Web::Routes::Hosts.rows.find { |entry| entry.id == rig.host_id }.not_nil!
      agent = Hotdish::Web::Routes::Hosts.host_page(host_tab_context("agent"), row)
      agent.should contain("Behind the panel")
      agent.scan(%(action="/hosts/#{rig.host_id}/upgrade")).size.should eq(2)
      Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ? WHERE id = ?", Hotdish::VERSION, rig.host_id)
      Hotdish::Web::Routes::Hosts.page(host_context).should_not contain("Behind the panel")
    ensure
      rig.finish
    end
  end
end

describe "move the panel page" do
  it "shows the form, and the result with a repoint command for servers that weren't told" do
    html = Hotdish::Web::Routes::Hosts.move_page(host_context)
    html.should contain("New address for hosts")
    html.should contain("Tell hosts")
    SpecSupport.add_remote_host("shelf")
    url, outcomes = Hotdish::Remote::Move.run("203.0.113.10", Hotdish::Audit::Actor.new("josh"))
    html = Hotdish::Web::Routes::Hosts.move_page(host_context, nil, "203.0.113.10", url, outcomes)
    html.should contain("Not connected")
    html.should contain("sudo hotdish agent repoint https://203.0.113.10:8041")
    Hotdish::Web::Routes::Hosts.page(host_context).should contain(%(href="/hosts/move"))
  end
end
