require "./remote_helper"
require "../../src/hotdish/remote/installer"
require "amber"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/hosts_controller"

alias Choices = Hotdish::HostHardening::Choices
alias Policy = Hotdish::HostHardening::Policy
alias Check = Hotdish::HostTypes::HardeningCheck

class ChoiceHost < SpecSupport::TestHost
  property checks : Array(Check) = [] of Check
  property knows_choices : Bool = true
  getter actions = [] of String
  getter sent = [] of Choices

  def hardening : Array(Check)
    @checks
  end

  def hardening(choices : Choices) : Array(Check)
    @sent << choices if knows_choices
    @checks
  end

  def hardening_choices? : Bool
    knows_choices
  end

  def harden(action : String) : String
    @actions << action
    "#{action} done"
  end

  def harden_apply(choices : Choices) : String
    return super unless knows_choices
    @sent << choices
    @actions << "apply"
    "apply done"
  end
end

def choice_checks : Array(Check)
  [
    Check.new("ssh_key_only", "SSH is key-only", false, "still allowed by: PasswordAuthentication", "harden"),
    Check.new("ssh_tailscale_only", "SSH listens only on tailscale", false, "listening on 0.0.0.0", "harden"),
    Check.new("firewall", "Firewall is active", false, "not loaded", "harden"),
    Check.new("journald", "Journal is persistent and capped at 2G", false, "storage or size cap isn't set", "harden"),
    Check.new("tailscale", "On tailscale", false, "tailscale isn't running on this server", "info"),
  ]
end

def choice_host(name : String, knows : Bool = true) : {Int64, ChoiceHost}
  id = SpecSupport.add_remote_host(name, nil, "online")
  host = ChoiceHost.new(id, name)
  host.checks = choice_checks
  host.knows_choices = knows
  Hotdish::Hosts.register(host)
  {id, host}
end

describe Hotdish::HostHardening::Choices do
  it "writes today's hardening for the default choices" do
    Choices.new.factory?.should be_true
    Choices.new.to_options.should eq("version=1\nssh_listen=tailscale\nssh_allow=\nssh_keys_only=yes\nfirewall=tailscale\nfirewall_allow=\nkernel=yes\nlogs=yes\nupdates=yes\ntime_sync=yes\nlibvirt_guests=yes\nagent_port=0\n")
  end

  it "turns what people paste into clean address and firewall lists" do
    Choices.parse_addresses("203.0.113.4, 10.0.0.0/8\n2001:DB8::/32 203.0.113.4").should eq(["203.0.113.4", "10.0.0.0/8", "2001:db8::/32"])
    Choices.parse_firewall("443\n51820/udp\n203.0.113.4\n203.0.113.0/24 port 8080\n53/any\n8000-8100").should eq([
      "443/tcp", "51820/udp", "203.0.113.4", "203.0.113.0/24 8080/tcp", "53/both", "8000-8100/tcp",
    ])
  end

  it "refuses things that aren't addresses or ports with a plain message" do
    expect_raises(Hotdish::HostHardening::ChoiceError, /isn't an IP address or range/) { Choices.parse_addresses("256.1.1.1") }
    expect_raises(Hotdish::HostHardening::ChoiceError, /isn't an IP address or range/) { Choices.parse_addresses("1.2.3.4;rm") }
    expect_raises(Hotdish::HostHardening::ChoiceError, /isn't a port/) { Choices.parse_firewall("70000") }
    expect_raises(Hotdish::HostHardening::ChoiceError, /protocol/) { Choices.parse_firewall("80/icmp") }
    expect_raises(Hotdish::HostHardening::ChoiceError, /two ports/) { Choices.parse_firewall("80 443") }
  end

  it "hands the helper its own strict format" do
    choices = Choices.new(ssh_listen: "allowlist", ssh_allow: ["203.0.113.4", "2001:db8::/32"], firewall: "extra",
      firewall_allow: ["443/tcp", "10.0.0.0/8", "203.0.113.0/24 8080/udp", "53/both"], kernel: false, agent_port: 8041)
    text = choices.to_options
    text.should contain("ssh_allow=203.0.113.4 2001:db8::/32\n")
    text.should contain("firewall_allow=any 443 tcp,10.0.0.0/8 any any,203.0.113.0/24 8080 udp,any 53 any\n")
    text.should contain("kernel=no\n")
    text.should contain("agent_port=8041\n")
    Choices.new(firewall_allow: ["443/tcp"]).to_options.should contain("firewall_allow=\n")
  end

  it "refuses choices that would leave ssh unreachable, but allows closing it on purpose" do
    expect_raises(Hotdish::HostHardening::ChoiceError, /add at least one address/) { Choices.new(ssh_listen: "allowlist").validate! }
    expect_raises(Hotdish::HostHardening::ChoiceError, /needs the firewall/) { Choices.new(ssh_listen: "allowlist", ssh_allow: ["1.2.3.4"], firewall: "off").validate! }
    expect_raises(Hotdish::HostHardening::ChoiceError, /isn't on Tailscale/) { Choices.new.validate!(tailscale: false) }
    Choices.new(ssh_listen: "closed", firewall: "off").validate!(tailscale: false)
  end
end

describe Hotdish::HostHardening::Policy do
  it "starts with the panel defaults exactly as before" do
    Policy.auto?.should be_true
    Policy.tailscale_ssh?.should be_true
    Policy.panel_choices.factory?.should be_true
  end

  it "lets a host override some choices and inherit the rest" do
    id = SpecSupport.add_remote_host("edge")
    Hotdish::Settings.set("hardening.logs", "false")
    Policy.save_overrides(id, {"firewall" => "off", "nonsense" => "x"})
    Policy.overrides(id).should eq({"firewall" => "off"})
    choices = Policy.effective(id)
    choices.firewall.should eq("off")
    choices.logs.should be_false
    choices.ssh_listen.should eq("tailscale")
  end

  it "keeps ssh reachable on a server without tailscale unless the host picked tailscale itself" do
    id = SpecSupport.add_remote_host("plain")
    Hotdish.db.writer.exec("UPDATE hosts SET tailscale = 0 WHERE id = ?", id)
    Policy.effective(id).ssh_listen.should eq("anywhere")
    Policy.effective(id).ssh_keys_only.should be_true
    Policy.save_overrides(id, {"ssh_listen" => "closed"})
    Policy.effective(id).ssh_listen.should eq("closed")
  end

  it "opens the agent port on the panel's own machine only in public mode" do
    Policy.effective(1_i64).agent_port.should eq(0)
    Hotdish::Settings.set("agent.connect", "public")
    Policy.effective(1_i64).agent_port.should eq(8041)
    Hotdish::Settings.set("agent.listen", "0.0.0.0:9443")
    Policy.effective(1_i64).agent_port.should eq(9443)
    Hotdish::Settings.set("agent.listen", "::1")
    Policy.effective(1_i64).agent_port.should eq(8041)
    Hotdish::Settings.delete("agent.listen")
    ENV["HOTDISH_AGENT_LISTEN"] = "0.0.0.0:9555"
    begin
      Policy.effective(1_i64).agent_port.should eq(9555)
    ensure
      ENV.delete("HOTDISH_AGENT_LISTEN")
    end
    Policy.effective(SpecSupport.add_remote_host("far")).agent_port.should eq(0)
  end
end

describe "checklist with hardening choices" do
  it "puts deliberate offs under turned off by you, not under fixes or the badge" do
    checks = [
      Check.new("ssh_key_only", "SSH is key-only", true, "turned off", "off"),
      Check.new("firewall", "Firewall is active", false, "turned off, harden puts it back", "revert"),
      Check.new("journald", "Journal", false, "storage or size cap isn't set", "harden"),
      Check.new("sysctl", "Kernel", true, "all values match", "harden"),
    ]
    summary = Hotdish::HostHardening::Checklist.build(checks, Choices.new(ssh_keys_only: false, firewall: "off", logs: false))
    summary.turned_off.map(&.key).should eq(["ssh_key_only", "journald"])
    summary.turned_off.first.title.should eq("SSH still takes passwords")
    summary.fixes.map(&.key).should eq(["firewall"])
    summary.fixes.first.title.should eq("Remove the Hot Dish firewall")
    Hotdish::HostHardening::Checklist.needs_hardening?(checks.to_json, Choices.new(ssh_keys_only: false, firewall: "off", logs: false)).should be_false
    Hotdish::HostHardening::Checklist.needs_hardening?(checks.to_json).should be_true
  end

  it "says everything you turned on is in place when only offs are left" do
    checks = [Check.new("firewall", "Firewall", true, "x", "off"), Check.new("sysctl", "Kernel", true, "x", "harden")]
    Hotdish::HostHardening::Checklist.build(checks).headline.should eq("Everything you turned on is in place.")
  end

  it "reads whether a server is on tailscale from the new item or an old listen check" do
    Hotdish::HostHardening::Checklist.tailscale?(choice_checks).should be_false
    old = [Check.new("ssh_tailscale_only", "SSH", true, "listening on 100.64.0.10", "harden")]
    Hotdish::HostHardening::Checklist.tailscale?(old).should be_true
    Hotdish::HostHardening::Checklist.tailscale?([] of Check).should be_nil
  end
end

describe "hardening with choices" do
  before_each do
    Hotdish::HostHardening.settle = 0.seconds
    Hotdish::HostHardening.confirm_window = 0.seconds
  end

  it "sends the effective choices to the host and remembers what was applied" do
    id, host = choice_host("edge")
    Policy.save_overrides(id, {"ssh_listen" => "allowlist", "ssh_allow" => "203.0.113.4", "updates" => "false"})
    Hotdish::HostHardening.run_harden(id, "edge", Hotdish::Jobs::MemoryReporter.new)
    host.actions.should eq(["apply", "confirm"])
    applied = host.sent.last
    applied.ssh_listen.should eq("allowlist")
    applied.ssh_allow.should eq(["203.0.113.4"])
    applied.updates.should be_false
    Hotdish::HostHardening.applied_choices(id).should eq(applied)
    Hotdish::HostHardening.choices_changed?(id).should be_false
    Hotdish.db.reader.query_one("SELECT tailscale FROM hosts WHERE id = ?", id, as: Int64?).should eq(0)
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "keeps today's hardening on an old agent and refuses anything else with an update message" do
    id, host = choice_host("legacy", knows: false)
    Hotdish::HostHardening.run_harden(id, "legacy", Hotdish::Jobs::MemoryReporter.new)
    host.actions.should eq(["apply", "confirm"])
    host.sent.should be_empty
    Hotdish::HostHardening.choices_supported?(id).should be_false
    host.actions.clear
    Policy.save_overrides(id, {"firewall" => "off"})
    error = expect_raises(Hotdish::Host::Error) { Hotdish::HostHardening.run_harden(id, "legacy", Hotdish::Jobs::MemoryReporter.new) }
    error.message.not_nil!.should start_with("update legacy to change these")
    host.actions.should be_empty
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "re-applies with the trial when a hardened host's choices change, and only then" do
    id, host = choice_host("tidy")
    Hotdish::HostHardening.save_choices(id, "tidy", {"logs" => "false"}, Hotdish::Audit::Actor.new("josh")).should be_nil
    Hotdish::HostHardening.run_harden(id, "tidy", Hotdish::Jobs::MemoryReporter.new)
    host.actions.clear
    job_id = Hotdish::HostHardening.save_choices(id, "tidy", {"logs" => "false", "kernel" => "false"}, Hotdish::Audit::Actor.new("josh")).not_nil!
    SpecSupport.eventually(5.seconds) { Hotdish::Jobs.find(job_id).try(&.finished?) }
    Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
    host.actions.should eq(["apply", "confirm"])
    host.sent.last.kernel.should be_false
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "doesn't harden new servers by itself when that's turned off" do
    id, host = choice_host("fresh")
    Hotdish::Settings.set("hardening.auto", "false")
    Hotdish::HostHardening.automatic(id).should be_nil
    host.actions.should be_empty
    Hotdish.db.reader.query_one("SELECT auto_hardened_at FROM hosts WHERE id = ?", id, as: Int64?).should be_nil
  ensure
    Hotdish::Hosts.unregister(id) if id
  end

  it "reads per host choices from the security form and only keeps lists that are used" do
    params = HTTP::Params.parse("ssh_listen=allowlist&ssh_allow=203.0.113.4%0A10.0.0.0%2F8&firewall=default&firewall_allow=443&logs=false&kernel=default")
    Hotdish::Web::Forms::HardeningChoices.parse(params).should eq({"ssh_listen" => "allowlist", "logs" => "false", "ssh_allow" => "203.0.113.4\n10.0.0.0/8"})
  end

  it "doesn't flag a host as not hardened for things you turned off" do
    id, _ = choice_host("badge")
    checks = [Check.new("firewall", "Firewall is active", false, "not loaded", "harden")]
    Hotdish::HostHardening.store(id, checks)
    Hotdish::Web::Presenters::HostInventory.rows.find { |row| row.id == id }.not_nil!.needs_hardening.should be_true
    Policy.save_overrides(id, {"firewall" => "off"})
    Hotdish::Web::Presenters::HostInventory.rows.find { |row| row.id == id }.not_nil!.needs_hardening.should be_false
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end

describe "servers reaching the panel without tailscale" do
  it "listens on tailscale or loopback by default and never wider unless asked" do
    Hotdish::Remote.default_listen("100.64.0.1", nil, false).should eq("100.64.0.1:8041")
    Hotdish::Remote.default_listen(nil, nil, false).should eq("127.0.0.1:8041")
    Hotdish::Remote.default_listen(nil, nil, true).should eq("0.0.0.0:8041")
    Hotdish::Remote.default_listen("100.64.0.1", nil, true).should eq("0.0.0.0:8041")
  end

  it "follows HOTDISH_AGENT_LISTEN, which the docker image sets" do
    Hotdish::Remote.default_listen(nil, "0.0.0.0:8041", false).should eq("0.0.0.0:8041")
    Hotdish::Remote.default_listen(nil, "0.0.0.0", false).should eq("0.0.0.0:8041")
    Hotdish::Remote.default_listen(nil, "::", false).should eq("[::]:8041")
    Hotdish::Remote.default_listen("100.64.0.1", "  ", false).should eq("100.64.0.1:8041")
  end

  it "lets an explicit agent.listen win over public mode" do
    Hotdish::Settings.set("agent.connect", "public")
    Hotdish::Remote.listen_address.should eq("0.0.0.0:8041")
    Hotdish::Settings.set("agent.listen", "203.0.113.10:8041")
    Hotdish::Remote.listen_address.should eq("203.0.113.10:8041")
  end

  it "turns what people paste into the agent address" do
    Hotdish::Remote.public_url_for("203.0.113.10").should eq("https://203.0.113.10:8041")
    Hotdish::Remote.public_url_for("https://panel.example.com/").should eq("https://panel.example.com:8041")
    Hotdish::Remote.public_url_for("panel.example.com:9443").should eq("https://panel.example.com:9443")
    Hotdish::Remote.public_url_for("2001:db8::10").should eq("https://[2001:db8::10]:8041")
    expect_raises(Hotdish::Remote::Error, /doesn't look like/) { Hotdish::Remote.public_url_for("not a host") }
    expect_raises(Hotdish::Remote::Error, /between 1 and 65535/) { Hotdish::Remote.public_url_for("1.2.3.4:0") }
  end

  it "adds the public name to the certificate names once" do
    Hotdish::Settings.set("agent.tls_names", "panel.example.ts.net")
    Hotdish::Remote.remember_public_name("https://203.0.113.10:8041")
    Hotdish::Remote.remember_public_name("https://203.0.113.10:8041")
    Hotdish::Settings.list("agent.tls_names").should eq(["panel.example.ts.net", "203.0.113.10"])
  end

  it "adds a server without tailscale in public mode and tells the installer to skip it" do
    Hotdish::Settings.set("agent.connect", "public")
    Hotdish::Settings.set("hardening.tailscale_ssh", "false")
    Hotdish::Settings.set("hardening.updates", "false")
    request = Hotdish::Remote::Installer::Request.new("203.0.113.9", 22, "root", "pw", nil, nil, nil, true, false)
    installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.new("josh"), "https://203.0.113.10:8041", Hotdish::Jobs::MemoryReporter.new)
    probe = Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=24.04\narch=x86_64\nhostname=x\nuid=0\nkvm=yes\nsudo=root\ntailscale_ip=\n")
    installer.tailscale_key_for(probe, "x").should be_nil
    installer.use_tailscale.should be_false
    flags = installer.install_flags
    flags.should eq(["--no-tailscale", "--no-tailscale-ssh", "--no-auto-updates"])
    Hotdish::Remote::Installer.install_command("/tmp/hotdish-install.abcdef", "root", "https://203.0.113.10:8041", "br0", flags).should contain("--no-harden --no-tailscale --no-tailscale-ssh --no-auto-updates")
  end

  it "stops in public mode when you picked tailscale and no key can be made" do
    Hotdish::Settings.set("agent.connect", "public")
    request = Hotdish::Remote::Installer::Request.new("203.0.113.9", 22, "root", "pw", nil, nil, nil, true, true)
    installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.new("josh"), "https://203.0.113.10:8041", Hotdish::Jobs::MemoryReporter.new)
    probe = Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=24.04\narch=x86_64\nhostname=x\nuid=0\nkvm=yes\nsudo=root\ntailscale_ip=\n")
    expect_raises(Hotdish::Remote::Installer::Failure, /you picked Use Tailscale on this host/) { installer.tailscale_key_for(probe, "x") }
  end

  it "refuses a server without tailscale while the panel only takes tailscale" do
    request = Hotdish::Remote::Installer::Request.new("203.0.113.9", 22, "root", "pw", nil, nil, nil, true, false)
    installer = Hotdish::Remote::Installer.new(request, Hotdish::Audit::Actor.new("josh"), "https://p:8041", Hotdish::Jobs::MemoryReporter.new)
    probe = Hotdish::Remote::Installer::Probe.parse("os_id=ubuntu\nos_version=24.04\narch=x86_64\nhostname=x\nuid=0\nkvm=yes\nsudo=root\ntailscale_ip=\n")
    expect_raises(Hotdish::Remote::Installer::Failure, /only takes hosts over tailscale/) { installer.tailscale_key_for(probe, "x") }
    Hotdish::Remote::Installer.new(Hotdish::Remote::Installer::Request.new("203.0.113.9", 22, "root", "pw", nil, nil, nil, true), Hotdish::Audit::Actor.new("josh"), "https://p:8041", Hotdish::Jobs::MemoryReporter.new).install_flags.should be_empty
  end

  it "keeps the tailscale choice for a retry and reads it from the form" do
    fields = Hotdish::Web::Params::Fields{"address" => "203.0.113.9", "username" => "root", "password" => "pw", "tailscale" => "no"}
    request = Hotdish::Remote::Installer::Request.from_fields(fields)
    request.tailscale.should be_false
    id = Hotdish::Remote::Installer::Pending.save(request)
    Hotdish::Remote::Installer::Pending.request_for(id).not_nil!.tailscale.should be_false
    fields.delete("tailscale")
    Hotdish::Remote::Installer::Request.from_fields(fields).tailscale.should be_true
  end
end

describe "old agents and your hardening choices" do
  it "logs a job once per agent version instead of skipping an old agent silently" do
    id, host = choice_host("elder", knows: false)
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.1.1' WHERE id = ?", id)
    Hotdish::Settings.set("hardening.updates", "false")
    job_id = Hotdish::HostHardening.automatic(id).not_nil!
    SpecSupport.eventually(5.seconds) { Hotdish::Jobs.find(job_id).try(&.finished?) }
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("failed")
    job.error.to_s.should start_with("update elder to change these")
    Hotdish::Jobs.find(job_id).not_nil!.log.should contain("left elder alone")
    Hotdish::HostHardening.automatic(id).should be_nil
    host.actions.should be_empty
    Hotdish.db.reader.query_one("SELECT auto_hardened_at FROM hosts WHERE id = ?", id, as: Int64?).should be_nil
    row = Hotdish::Web::Presenters::HostInventory.rows.find { |candidate| candidate.id == id }.not_nil!
    row.choices_blocked.should be_true
    Hotdish.db.writer.exec("UPDATE hosts SET hardening_choices_ok = 1 WHERE id = ?", id)
    Hotdish::Web::Presenters::HostInventory.rows.find { |candidate| candidate.id == id }.not_nil!.choices_blocked.should be_false
  ensure
    Hotdish::Hosts.unregister(id) if id
  end
end

describe "a panel-only machine in public mode" do
  it "warns when the installer's firewall here still blocks the agent port" do
    path = File.join(SpecSupport.tmpdir, "hotdish.nft")
    File.write(path, "table inet hotdish {\n  chain input {\n    type filter hook input priority 0; policy drop;\n    iifname \"tailscale0\" accept\n  }\n}\n")
    Hotdish::Remote.panel_role = Hotdish::Role::Controller
    Hotdish::Settings.set("agent.connect", "public")
    Hotdish::Remote.firewall_blocks_agent_port?(8041, path).should be_true
    File.write(path, File.read(path).sub("iifname", "tcp dport 8041 accept\n    iifname"))
    Hotdish::Remote.firewall_blocks_agent_port?(8041, path).should be_false
    Hotdish::Remote.firewall_blocks_agent_port?(8041, File.join(SpecSupport.tmpdir, "missing")).should be_false
    Hotdish::Remote.panel_role = Hotdish::Role::All
    File.write(path, "policy drop;")
    Hotdish::Remote.firewall_blocks_agent_port?(8041, path).should be_true
    Hotdish::Remote.panel_role = Hotdish::Role::Agent
    Hotdish::Remote.firewall_blocks_agent_port?(8041, path).should be_false
  ensure
    Hotdish::Remote.panel_role = Hotdish::Role::All
  end
end
