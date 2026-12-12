require "./support/http"

class WebConfigHost < VMSpec::StubHost
  property saved : Hotdish::HostTypes::VmSetup = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-model", rng: true, discard: true, crash_recovery: true, disks: ["vda"])
  property running_setup : Hotdish::HostTypes::VmSetup? = nil

  def vm_config(name : String) : Hotdish::HostTypes::VmConfig
    info = domains[name]? || raise Hotdish::Host::NotFound.new("no domain #{name}")
    Hotdish::HostTypes::VmConfig.new(saved: @saved, running: info.state.up? ? (@running_setup || @saved) : nil, autostart: info.autostart, kvm: true)
  end

  def change_vm_config(name : String, change : Hotdish::HostTypes::VmConfigChange) : Hotdish::HostTypes::VmConfig
    @running_setup ||= @saved
    change.cpu_mode.try { |mode| @saved = @saved.copy_with(cpu_mode: mode) }
    change.watchdog.try { |on| @saved = @saved.copy_with(watchdog: on) }
    change.autostart.try do |on|
      info = domains[name]
      domains[name] = Hotdish::HostTypes::DomainInfo.new(name, info.uuid, info.state, info.vcpus, info.max_memory_kb, info.memory_kb, on, info.persistent, info.macs)
    end
    vm_config(name)
  end
end

private def pending_page(changes : Array(Hotdish::VMs::Pending::Change), restart : Hotdish::VMs::Restarts::Scheduled? = nil, locked : Bool = false, tab : String = "settings") : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm(locked: locked), tab)
  page.section = "setup"
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page.pending = Hotdish::VMs::Pending::State.new(changes, Time.utc.to_unix)
  page.restart = restart
  page
end

private def config_page(config : Hotdish::HostTypes::VmConfig?, error : String? = nil) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm(locked: false), "settings")
  page.section = "setup"
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page.config = config
  page.config_error = error
  page
end

private def web_config_vm(host : WebConfigHost) : Hotdish::VMs::VM
  VMSpec.setup(host)
  VMSpec.seed_pool
  vm = WebHttp.vm("web01")
  host.add_domain("web01")
  vm
end

describe "the restart banner" do
  cpu = Hotdish::VMs::Pending::Change.new("cpu_mode", "CPU model", "Like the server's CPU (host-model, EPYC)", "Exactly the server's CPU (host-passthrough)")

  it "shows each waiting change with before and after, and both ways to restart" do
    html = WebSpec.render_vm_show(pending_page([cpu]))
    html.should contain(%(id="pending-restart"))
    html.should contain("1 change applies at the next restart")
    html.should contain("Like the server&#39;s CPU (host-model, EPYC)")
    html.should contain("Exactly the server&#39;s CPU (host-passthrough)")
    html.should contain(%(action="/vms/web01/restart"))
    html.should contain(%(action="/vms/web01/restart/schedule"))
    html.should contain(%(type="datetime-local"))
    html.should contain("forces it off")
    html.should_not contain(%(action="/vms/web01/restart/cancel"))
  end

  it "stays off every tab but the two settings sections until a restart is scheduled" do
    {"overview", "monitoring", "network"}.each do |tab|
      WebSpec.render_vm_show(pending_page([cpu], tab: tab)).should_not contain("next restart")
    end
    scheduled = Hotdish::VMs::Restarts::Scheduled.new(1_i64, Time.utc.to_unix + 3600, "josh", Time.utc.to_unix, nil)
    html = WebSpec.render_vm_show(pending_page([cpu], scheduled, tab: "overview"))
    html.should contain(%(href="/vms/web01/settings/setup#pending-restart"))
    html.should_not contain("/vms/web01/restart/cancel")
  end

  it "shows a scheduled time with a way to cancel it, and says protected VMs are never forced off" do
    at = Time.utc.to_unix + 3600
    scheduled = Hotdish::VMs::Restarts::Scheduled.new(1_i64, at, "josh", Time.utc.to_unix, "local didn't answer, trying again in a minute")
    html = WebSpec.render_vm_show(pending_page([cpu], scheduled, locked: true))
    html.should contain("set by josh")
    html.should contain("didn&#39;t answer")
    html.should contain("Change time")
    html.should contain(%(action="/vms/web01/restart/cancel"))
    html.should contain("never forced off")
  end

  it "stays out of the way when nothing waits and nothing is scheduled" do
    WebSpec.render_vm_show(pending_page([] of Hotdish::VMs::Pending::Change)).should_not contain(%(id="pending-restart"))
  end
end

describe "the CPU and startup form" do
  saved = Hotdish::HostTypes::VmSetup.new(vcpus: 2, ram_mb: 2048_i64, cpu_mode: "host-passthrough", watchdog: true)

  it "shows the saved choices" do
    html = WebSpec.render_vm_show(config_page(Hotdish::HostTypes::VmConfig.new(saved: saved, running: saved, autostart: false, kvm: true)))
    html.should contain(%(id="vm-config"))
    html.should contain(%(<option value="host-passthrough" selected>Exactly the host's CPU, host-passthrough</option>))
    html.should contain(%(id="config_watchdog" name="watchdog" value="true" checked))
    html.should contain(%(id="config_autostart" name="autostart" value="true">))
    html.should contain(%(name="watchdog_shown"))
  end

  it "explains why the CPU model can't change on a server without KVM" do
    html = WebSpec.render_vm_show(config_page(Hotdish::HostTypes::VmConfig.new(saved: saved.copy_with(cpu_mode: "custom", cpu_model: "max"), running: nil, autostart: true, kvm: false)))
    html.should_not contain(%(id="config_cpu_mode"))
    html.should contain("without KVM")
  end

  it "shows why it couldn't check" do
    WebSpec.render_vm_show(config_page(nil, "Update rack first.")).should contain("Update rack first.")
  end
end

describe "VM config routes" do
  it "saves the form, then restarts on request" do
    host = WebConfigHost.new
    vm = web_config_vm(host)
    reply = WebBrowser.session.post("/vms/web01/config", {"tab" => "settings", "section" => "setup", "cpu_mode" => "host-passthrough", "watchdog_shown" => "1", "autostart_shown" => "1", "autostart" => "true"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01/settings/setup#vm-config")
    host.saved.cpu_mode.should eq("host-passthrough")
    host.saved.watchdog.should be_false
    Hotdish::VMs::Pending.waiting_ids.should contain(vm.id)
    WebBrowser.session.get("/vms").body.should_not contain("next restart")
    drift = WebBrowser.session.get("/system/drift").body
    drift.should contain("Changes that apply at the next restart")
    drift.should contain("CPU model")
    Hotdish::VMs::Drift.report(vm.host_id).missing_domains.should be_empty

    restart = WebBrowser.session.post("/vms/web01/restart", {"tab" => "overview"})
    restart.status.should eq(302)
    restart.location.not_nil!.should start_with("/jobs/")
    VMSpec.wait_idle
    host.calls.should contain("power web01 start")
  end

  it "schedules and cancels a restart from the banner" do
    host = WebConfigHost.new
    vm = web_config_vm(host)
    at = (Time.local + 2.days).to_s("%Y-%m-%dT%H:%M")
    reply = WebBrowser.session.post("/vms/web01/restart/schedule", {"tab" => "overview", "at" => at})
    reply.status.should eq(302)
    scheduled = Hotdish::VMs::Restarts.find?(vm.id).not_nil!
    Time.unix(scheduled.run_at).to_local.to_s("%Y-%m-%dT%H:%M").should eq(at)
    scheduled.actor.should eq("admin")
    bad = WebBrowser.session.post("/vms/web01/restart/schedule", {"tab" => "overview", "at" => "tomorrow"})
    bad.status.should eq(302)
    Hotdish::VMs::Restarts.find?(vm.id).not_nil!.run_at.should eq(scheduled.run_at)
    WebBrowser.session.post("/vms/web01/restart/cancel", {"tab" => "overview"}).status.should eq(302)
    Hotdish::VMs::Restarts.find?(vm.id).should be_nil
  end

  it "reads and changes the config over the API, and schedules a restart with an offset" do
    host = WebConfigHost.new
    vm = web_config_vm(host)
    api = WebBrowser.token
    got = api.get("/api/v1/vms/web01/config")
    got.status.should eq(200)
    got.json["config"]["saved"]["cpu_mode"].as_s.should eq("host-model")
    got.json["pending"]["changes"].as_a.should be_empty
    got.json["dns"]["override"].raw.should be_nil

    changed = api.post_json("/api/v1/vms/web01/config", %({"cpu_mode": "host-passthrough", "autostart": false}))
    changed.status.should eq(200)
    changed.json["config"]["autostart"].as_bool.should be_false
    changed.json["pending"]["changes"][0]["key"].as_s.should eq("cpu_mode")
    Hotdish.db.reader.query_one("SELECT autostart FROM vms WHERE id = ?", vm.id, as: Int64).should eq(0)

    nothing = api.post_json("/api/v1/vms/web01/config", %({"cpu_mode": "host-passthrough"}))
    nothing.status.should eq(422)

    at = (Time.utc + 1.day).to_rfc3339
    scheduled = api.post_json("/api/v1/vms/web01/restart", %({"at": "#{at}"}))
    scheduled.status.should eq(200)
    scheduled.json["restart"]["run_at"].as_i64.should eq(Time.parse_rfc3339(at).to_unix)
    api.post_json("/api/v1/vms/web01/restart/cancel", "{}").status.should eq(200)
    now = api.post_json("/api/v1/vms/web01/restart", "{}")
    now.status.should eq(200)
    now.json["job_id"].as_i64.should be > 0
    VMSpec.wait_idle
  end

  it "shows the VM's DNS servers on the network tab and changes them" do
    host = WebConfigHost.new
    host.exec_timeout_on_netplan = false
    vm = web_config_vm(host)
    Hotdish.db.writer.exec("UPDATE ips SET vm_id = ?, state = 'used', is_primary = 1 WHERE id = (SELECT MIN(id) FROM ips WHERE state = 'free')", vm.id)
    page = WebBrowser.session.get("/vms/web01/network")
    page.body.should contain(%(id="dns"))
    page.body.should contain("1.1.1.1, 9.9.9.9")
    reply = WebBrowser.session.post("/vms/web01/dns", {"tab" => "network", "dns" => "8.8.8.8"})
    reply.status.should eq(302)
    reply.location.not_nil!.should start_with("/jobs/")
    VMSpec.wait_idle
    Hotdish::VMs::VmDns.for(vm.id).should eq(["8.8.8.8"])
    back = WebBrowser.session.post("/vms/web01/dns", {"tab" => "network", "use_range" => "true"})
    back.location.not_nil!.should start_with("/jobs/")
    VMSpec.wait_idle
    Hotdish::VMs::VmDns.for(vm.id).should be_nil
  end
end
