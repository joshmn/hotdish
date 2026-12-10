require "./remote_helper"
require "../../src/hotdish/remote/installer"
require "amber"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"

alias HardeningCheck = Hotdish::HostTypes::HardeningCheck
alias Checklist = Hotdish::HostHardening::Checklist

class ScriptedHardenHost < SpecSupport::TestHost
  property checks : Array(Hotdish::HostTypes::HardeningCheck) = [] of Hotdish::HostTypes::HardeningCheck
  property apply_error : String? = nil
  getter actions = [] of String

  def hardening : Array(Hotdish::HostTypes::HardeningCheck)
    @checks
  end

  def harden(action : String) : String
    @actions << action
    if action == "apply" && (message = @apply_error)
      raise Hotdish::Host::Error.new(message)
    end
    "#{action} done"
  end
end

class KeptHardenHost < ScriptedHardenHost
  def harden(action : String) : String
    actions << action
    "ssh and the firewall were already locked down, #{Hotdish::HostHardening::NOTHING_TO_CONFIRM}"
  end
end

def install_job : {Hotdish::Remote::Installer, Hotdish::Jobs::MemoryReporter}
  request = Hotdish::Remote::Installer::Request.new("203.0.113.9", 22, "root", "hunter2", nil, nil, nil, true)
  reporter = Hotdish::Jobs::MemoryReporter.new
  {Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.new("josh"), "https://p:8041", reporter), reporter}
end

def real_host_checks : Array(HardeningCheck)
  [
    HardeningCheck.new("ssh_key_only", "SSH is key-only", false, "still allowed by: PasswordAuthentication", "harden"),
    HardeningCheck.new("ssh_tailscale_only", "SSH listens only on tailscale", false, "listening on 0.0.0.0 ::", "harden"),
    HardeningCheck.new("firewall", "Firewall is active", false, "the hotdish nftables table with default drop isn't loaded", "harden"),
    HardeningCheck.new("bridge_nf", "VM firewalls can work", true, "iptables bridge filtering is on for vm firewalls, ip6tables and arptables are off", "harden"),
    HardeningCheck.new("nwfilter", "VM traffic filter is defined", true, "clean-traffic exists", "manual"),
    HardeningCheck.new("vnc_localhost", "VNC is loopback only", true, "no public vnc listeners", "manual"),
    HardeningCheck.new("apparmor", "AppArmor is enforcing", true, "apparmor is loaded and libvirt profiles are on", "manual"),
    HardeningCheck.new("sysctl", "Kernel sysctls are hardened", false, "differs: net.ipv4.conf.all.send_redirects=1 kernel.kptr_restrict=1, forwarding stays on because the libvirt network default shares this server's connection", "harden"),
    HardeningCheck.new("unattended_upgrades", "Unattended security upgrades are on", true, "installed, runs daily, no automatic reboots", "harden"),
    HardeningCheck.new("chrony", "Time sync is running", true, "chrony is active", "harden"),
    HardeningCheck.new("journald", "Journal is persistent and capped at 2G", false, "storage or size cap isn't set", "harden"),
    HardeningCheck.new("storage", "VM storage is off the root filesystem", false, "/var/lib/hotdish/host is on the same disk as the system (/)", "info"),
    HardeningCheck.new("empty_passwords", "No account has an empty password", true, "every account has a password or is locked", "manual"),
    HardeningCheck.new("accounts", "Accounts with a password", true, "accounts with a password: user", "info"),
  ]
end

def old_agent_checks : Array(HardeningCheck)
  [
    HardeningCheck.new("ssh_key_only", "SSH is key-only", false, "check PasswordAuthentication"),
    HardeningCheck.new("accounts", "No account has a password", false, "passwords set or left empty for user "),
  ]
end

def scripted_host(name : String, checks : Array(HardeningCheck) = real_host_checks) : {Int64, ScriptedHardenHost}
  id = SpecSupport.add_remote_host(name, nil, "online")
  host = ScriptedHardenHost.new(id, name)
  host.checks = checks
  Hotdish::Hosts.register(host)
  {id, host}
end

def harden_state(id : Int64) : {Int64?, Int64?, String?}
  Hotdish.db.reader.query_one("SELECT hardened_at, auto_hardened_at, harden_error FROM hosts WHERE id = ?", id, as: {Int64?, Int64?, String?})
end

def wait_for_job(id : Int64) : Hotdish::Jobs::Job
  SpecSupport.eventually(5.seconds) { Hotdish::Jobs.find(id).try(&.finished?) }
  Hotdish::Jobs.find(id).not_nil!
end

def security_context(id : Int64) : HTTP::Server::Context
  request = HTTP::Request.new("GET", "/hosts/#{id}/security", HTTP::Headers{"Host" => "panel.tailnet.ts.net"})
  context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", nil, "csrf-token", true)
  context.request.matched_route.params["tab"] = "security"
  context
end

def fresh_security(id : Int64) : String
  context = security_context(id)
  context.request.matched_route.params["id"] = id.to_s
  context.request.matched_route.params["tab"] = "security"
  Hotdish::Web::Controllers::HostsController.new(context).fresh_tab
end

describe Hotdish::HostHardening::Checklist do
  it "turns the real host's result into one headline and plain groups" do
    summary = Checklist.build(real_host_checks)
    summary.current.should be_true
    summary.headline.should eq("5 things to fix. Harden fixes all of them.")
    summary.fixes.map(&.key).should eq(["ssh_key_only", "ssh_tailscale_only", "firewall", "sysctl", "journald"])
    summary.needs_you.should be_empty
    summary.good_to_know.map(&.key).should eq(["storage", "accounts"])
    summary.fine.map(&.key).should contain("chrony")
    summary.items.each { |item| item.why.should_not be_empty }
  end

  it "treats passwords on accounts as good to know, not a failure" do
    accounts = Checklist.build(real_host_checks).good_to_know.find { |item| item.key == "accounts" }.not_nil!
    accounts.title.should eq("Passwords on accounts are fine")
    accounts.why.should contain("SSH doesn't take them")
    accounts.detail.should eq("accounts with a password: user")
  end

  it "gives storage on the root disk plain advice instead of pretending Harden fixes it" do
    storage = Checklist.build(real_host_checks).good_to_know.find { |item| item.key == "storage" }.not_nil!
    storage.title.should eq("VM disks share the system disk")
    storage.todo.not_nil!.should contain("Disk on the Overview tab")
  end

  it "puts things Harden can't fix under needs you with the exact steps" do
    checks = real_host_checks.map { |check| check.key == "apparmor" ? HardeningCheck.new("apparmor", check.label, false, "apparmor is not loaded", "manual") : check }
    summary = Checklist.build(checks)
    summary.headline.should eq("6 things to fix. Harden fixes 5 of them.")
    item = summary.needs_you.first
    item.key.should eq("apparmor")
    item.todo.not_nil!.should contain("sudo systemctl enable --now apparmor")
  end

  it "says the server is locked down when nothing is left and words single fixes plainly" do
    fixed = real_host_checks.map { |check| HardeningCheck.new(check.key, check.label, true, check.detail, check.fix) }
    Checklist.build(fixed).headline.should eq("This host is locked down.")
    one = fixed.map { |check| check.key == "firewall" ? HardeningCheck.new("firewall", check.label, false, "", "harden") : check }
    Checklist.build(one).headline.should eq("1 thing to fix. Harden fixes it.")
    manual = fixed.map { |check| check.key == "vnc_localhost" ? HardeningCheck.new("vnc_localhost", check.label, false, "", "manual") : check }
    Checklist.build(manual).headline.should eq("1 thing to fix. Harden can't fix it, the steps are below.")
  end

  it "shows vm firewalls being off because of docker as good to know" do
    checks = [HardeningCheck.new("bridge_nf", "VM firewalls can work", true, "vm firewalls are off on this server because docker is installed and it drops forwarded traffic", "info")]
    item = Checklist.build(checks).good_to_know.first
    item.title.should eq("VM firewalls are off on this host")
  end

  it "spots an old agent and still knows what needs hardening" do
    Checklist.current?(old_agent_checks).should be_false
    Checklist.needs_hardening?(old_agent_checks.to_json).should be_true
    Checklist.needs_hardening?(nil).should be_false
    Checklist.needs_hardening?("not json").should be_false
    Checklist.build(old_agent_checks).good_to_know.map(&.key).should eq(["accounts"])
  end

  it "reads the new fix field and still parses checks from old agents" do
    parsed = Array(HardeningCheck).from_json(%([{"key":"firewall","label":"Firewall","ok":false,"detail":"x"},{"key":"storage","label":"S","ok":false,"detail":"y","fix":"info"}]))
    parsed[0].fix.should be_nil
    parsed[1].fix.should eq("info")
  end
end

describe "hardening jobs" do
  before_each do
    Hotdish::HostHardening.settle = 0.seconds
    Hotdish::HostHardening.confirm_window = 0.seconds
  end

  it "applies, confirms, records it and refreshes the cached checks" do
    id, host = scripted_host("edge")
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::HostHardening.run_harden(id, "edge", reporter)
    host.actions.should eq(["apply", "confirm"])
    hardened, _, error = harden_state(id)
    hardened.should_not be_nil
    error.should be_nil
    Hotdish::HostHardening.cached(id).not_nil!.size.should eq(real_host_checks.size)
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "skips the confirm when ssh and the firewall were already locked down" do
    id = SpecSupport.add_remote_host("kept", nil, "online")
    host = KeptHardenHost.new(id, "kept")
    host.checks = real_host_checks
    Hotdish::Hosts.register(host)
    Hotdish::HostHardening.run_harden(id, "kept", Hotdish::Jobs::MemoryReporter.new)
    host.actions.should eq(["apply"])
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "refuses an old agent with a plain update first message and never applies" do
    id, host = scripted_host("old", old_agent_checks)
    error = expect_raises(Hotdish::Host::Error) { Hotdish::HostHardening.run_harden(id, "old", Hotdish::Jobs::MemoryReporter.new) }
    error.message.not_nil!.should start_with("update old first")
    host.actions.should be_empty
    harden_state(id)[2].not_nil!.should contain("update old first")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end

describe "automatic hardening when a host connects" do
  before_each do
    Hotdish::HostHardening.settle = 0.seconds
    Hotdish::HostHardening.confirm_window = 0.seconds
  end

  it "hardens a never hardened host once, audits it and logs why" do
    id, host = scripted_host("fresh")
    job_id = Hotdish::HostHardening.automatic(id).not_nil!
    job = wait_for_job(job_id)
    job.status.should eq("succeeded")
    job.actor.should eq("system")
    job.log.should contain("fresh hasn't been hardened yet, so the panel is hardening it now, once")
    host.actions.should eq(["apply", "confirm"])
    Hotdish.db.reader.query_one("SELECT details FROM audit_log WHERE action = 'host.harden' AND target = 'host:fresh'", as: String).should contain("automatic")
    harden_state(id)[1].should_not be_nil
    Hotdish::HostHardening.automatic(id).should be_nil
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "never runs after a deliberate undo, even one from before it kept track" do
    id, host = scripted_host("undone")
    Hotdish::Audit.record("host.unharden", Hotdish::Audit::Actor.new("josh"), target: "host:undone")
    Hotdish::HostHardening.automatic(id).should be_nil
    harden_state(id)[1].should be_nil
    host.actions.should be_empty
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "waits for an old agent to be updated and caches what it saw for the badge" do
    id, host = scripted_host("legacy", old_agent_checks)
    Hotdish::HostHardening.automatic(id).should be_nil
    harden_state(id)[1].should be_nil
    host.actions.should be_empty
    Hotdish::Web::Presenters::HostInventory.rows.find { |row| row.id == id }.not_nil!.needs_hardening.should be_true
    host.checks = real_host_checks
    job_id = Hotdish::HostHardening.automatic(id).not_nil!
    wait_for_job(job_id).status.should eq("succeeded")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "leaves a host alone while its install is still running, and leaves the local host alone" do
    id, host = scripted_host("busy")
    Hotdish::HostHardening.start_installing("busy")
    Hotdish::HostHardening.automatic(id).should be_nil
    Hotdish::HostHardening.done_installing("busy")
    Hotdish::HostHardening.automatic(1_i64).should be_nil
    host.actions.should be_empty
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "marks a host that is already locked down without starting a job" do
    fixed = real_host_checks.map { |check| HardeningCheck.new(check.key, check.label, check.fix == "harden" ? true : check.ok, check.detail, check.fix) }
    id, host = scripted_host("tidy", fixed)
    Hotdish::HostHardening.automatic(id).should be_nil
    harden_state(id)[1].should_not be_nil
    host.actions.should be_empty
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end

describe "hardening at the end of an install" do
  before_each do
    Hotdish::HostHardening.settle = 0.seconds
    Hotdish::HostHardening.confirm_window = 0.seconds
  end

  it "locks the new server down as the last step" do
    id, host = scripted_host("newbox")
    installer, reporter = install_job
    installer.lock_down(id, "newbox")
    host.actions.should eq(["apply", "confirm"])
    reporter.lines.should contain("newbox is locked down")
    hardened, automatic, _ = harden_state(id)
    hardened.should_not be_nil
    automatic.should_not be_nil
    Hotdish::HostHardening.automatic(id).should be_nil
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "fails only the hardening step with a plain message when the server could lock people out" do
    id, host = scripted_host("nokeys")
    host.apply_error = "turn on tailscale ssh on the security tab first, or add an ssh key for a user. hardening turns off ssh passwords and you'd be locked out"
    installer, _ = install_job
    error = expect_raises(Hotdish::Remote::Installer::HardenFailed) { installer.lock_down(id, "nokeys") }
    message = error.message.not_nil!
    message.should contain("nokeys is added and connected, but locking it down didn't finish")
    message.should contain("turn on tailscale ssh")
    message.should contain("Security on its Maintenance tab and press Try again")
    harden_state(id)[2].not_nil!.should contain("turn on tailscale ssh")
    rows = Hotdish::Web::Presenters::HostInventory.rows
    rows.find { |row| row.id == id }.not_nil!.needs_hardening.should be_true
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "says update first when the agent is too old" do
    id, _ = scripted_host("aged", old_agent_checks)
    installer, _ = install_job
    error = expect_raises(Hotdish::Remote::Installer::HardenFailed) { installer.lock_down(id, "aged") }
    error.message.not_nil!.should contain("update aged first")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end

describe "not hardened badge and security tab" do
  it "shows the badge on the hosts list and the host page only when Harden has something to fix" do
    id, host = scripted_host("badge")
    Hotdish::HostHardening.refresh(id, host)
    html = Hotdish::Web::Controllers::HostsController.new(security_context(id)).index
    html.should contain(%(href="/hosts/#{id}/security">Not hardened</a>))
    row = Hotdish::Web::Presenters::HostInventory.rows.find { |entry| entry.id == id }.not_nil!
    Hotdish::Web::Controllers::HostsController.new(security_context(id)).host_page(row).should contain("Not hardened")
    fixed = real_host_checks.map { |check| HardeningCheck.new(check.key, check.label, check.fix == "harden" ? true : check.ok, check.detail, check.fix) }
    Hotdish::HostHardening.store(id, fixed)
    Hotdish::Web::Controllers::HostsController.new(security_context(id)).index.should_not contain("Not hardened")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "renders the headline, the groups and a one click harden button, and caches the checks" do
    id, _ = scripted_host("tab")
    html = fresh_security(id)
    html.should contain("5 things to fix. Harden fixes all of them.")
    html.should contain("Harden will change these")
    html.should contain("Worth knowing")
    html.should contain("Passwords on accounts are fine")
    html.should contain("checks already pass")
    html.should contain(%(action="/hosts/#{id}/harden"))
    html.should contain(%(<button class="btn btn-primary" type="button" data-bs-toggle="modal" data-bs-target="#modal_harden">Harden this host</button>))
    html.should contain(%(<button class="btn btn-primary" id="harden_submit" type="submit" disabled>Harden</button>))
    html.should contain(%(data-ack-input))
    html.should contain("Checked just now.")
    html.should_not contain("data-host-live-url")
    html.should_not contain("Checking")
    html.should_not contain("<html")
    html.should_not contain("Needs you")
    Hotdish::HostHardening.cached(id).should_not be_nil
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "shows the cached checks right away with Harden off, and loads the fresh ones in the background" do
    id, host = scripted_host("cached")
    row = Hotdish::Web::Presenters::HostInventory.rows.find { |entry| entry.id == id }.not_nil!
    empty = Hotdish::Web::Controllers::HostsController.new(security_context(id)).host_page(row)
    empty.should contain(%(data-host-live-url="/hosts/#{id}/security/fresh"))
    empty.should contain("</span>Checking</span>")
    empty.should contain("Not checked yet.")
    empty.should_not contain("Harden this host")
    empty.should contain(%(src="/assets/js/hosts.js?v=))
    empty.should contain(%(action="/hosts/#{id}/harden/undo"))
    empty.should contain(%(id="hardening-choices"))
    Hotdish::HostHardening.cached(id).should be_nil
    Hotdish::HostHardening.store(id, host.checks)
    Hotdish.db.writer.exec("UPDATE hosts SET hardening_checked_at = unixepoch() - 600 WHERE id = ?", id)
    cached = Hotdish::Web::Controllers::HostsController.new(security_context(id)).host_page(row)
    cached.should contain("5 things to fix. Harden fixes all of them.")
    cached.should contain("Checked 10 min ago.")
    cached.should contain("</span>Checking again</span>")
    cached.should contain(%(data-bs-target="#modal_harden" disabled>Harden this host</button>))
    fresh = fresh_security(id)
    fresh.should contain(%(data-bs-target="#modal_harden">Harden this host</button>))
    fresh.should contain("Checked just now.")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "keeps the cached checks and shows the error when the fresh check fails" do
    id, host = scripted_host("flaky")
    Hotdish::HostHardening.store(id, host.checks)
    Hotdish::Hosts.unregister(id)
    html = fresh_security(id)
    html.should contain("This host isn&#39;t connected, so the checks can&#39;t run. The results below are from the last check,")
    html.should contain("5 things to fix. Harden fixes all of them.")
    html.should_not contain("Harden this host")
    html.should_not contain("data-host-live-url")
  end

  it "offers try again after a failed hardening" do
    id, _ = scripted_host("retry")
    Hotdish.db.writer.exec("UPDATE hosts SET harden_error = 'turn on tailscale ssh first' WHERE id = ?", id)
    html = fresh_security(id)
    html.should contain("Try again")
    html.should contain("The last try didn")
    html.should contain("finish: turn on tailscale ssh first")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "tells an old agent to update first instead of offering Harden" do
    id, _ = scripted_host("dusty", old_agent_checks)
    html = fresh_security(id)
    html.should contain("Update the agent first")
    html.should_not contain("Harden this host")
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end
