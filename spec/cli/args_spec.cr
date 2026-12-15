require "../spec_helper"
require "../../src/hotdish/cli/args"

alias A = Hotdish::CLI::Args

describe Hotdish::CLI::Args do
  it "parses serve" do
    options = A.serve(["--role", "controller", "--host-driver", "fake", "--config", "/tmp/c.yml"])
    options.role.should eq(Hotdish::Role::Controller)
    A.serve(["--role", "panel"]).role.should eq(Hotdish::Role::Controller)
    Hotdish::Config.from_yaml("role: panel").role.should eq(Hotdish::Role::Controller)
    options.host_driver.should eq("fake")
    options.config_path.should eq("/tmp/c.yml")
    A.serve([] of String).role.should be_nil
  end

  it "rejects bad serve input" do
    expect_raises(Hotdish::CLI::UsageError) { A.serve(["--role", "boss"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.serve(["--host-driver", "xen"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.serve(["extra"]) }
    expect_raises(Hotdish::CLI::UsageError, /isn't an option here/) { A.serve(["--nope"]) }
    expect_raises(Hotdish::CLI::UsageError, /needs a value/) { A.serve(["--role"]) }
  end

  it "parses admin" do
    options = A.admin(["create", "josh", "--password-stdin"])
    options.action.should eq("create")
    options.username.should eq("josh")
    options.password_stdin.should be_true
    A.admin(["passwd"]).username.should eq("admin")
    A.admin(["reset-2fa", "josh"]).action.should eq("reset-2fa")
    expect_raises(Hotdish::CLI::UsageError, /--password-stdin doesn't go with reset-2fa/) { A.admin(["reset-2fa", "josh", "--password-stdin"]) }
    reset = A.admin(["reset-backup-key", "--yes"])
    reset.action.should eq("reset-backup-key")
    reset.yes.should be_true
    A.admin(["reset-backup-key"]).yes.should be_false
    expect_raises(Hotdish::CLI::UsageError, /takes no username/) { A.admin(["reset-backup-key", "josh"]) }
    expect_raises(Hotdish::CLI::UsageError, /--password-stdin doesn't go with reset-backup-key/) { A.admin(["reset-backup-key", "--password-stdin"]) }
    expect_raises(Hotdish::CLI::UsageError, /--yes is only for reset-backup-key/) { A.admin(["passwd", "josh", "--yes"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.admin(["delete"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.admin([] of String) }
  end

  it "parses agent enroll" do
    options = A.enroll(["tok", "--panel", "https://p.ts.net"])
    options.token.should eq("tok")
    options.token_stdin.should be_false
    options.panel.should eq("https://p.ts.net")
    piped = A.enroll(["--token-stdin", "--panel", "https://p.ts.net"])
    piped.token.should be_nil
    piped.token_stdin.should be_true
    expect_raises(Hotdish::CLI::UsageError, /--panel/) { A.enroll(["tok"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.enroll(["--panel", "x"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.enroll(["tok", "--token-stdin", "--panel", "x"]) }
  end

  it "parses export" do
    options = A.export(["--out", "kit.tar.age", "--passphrase-stdin"])
    options.path.should eq("kit.tar.age")
    options.passphrase_stdin.should be_true
    expect_raises(Hotdish::CLI::UsageError, /--out/) { A.export([] of String) }
  end

  it "parses import and setting" do
    A.import(["kit.tar.age", "--passphrase-stdin", "--force"]).path.should eq("kit.tar.age")
    options = A.import(["--from-s3", "--recovery-kit", "kit.age"])
    options.from_s3.should be_true
    options.recovery_kit.should eq("kit.age")
    expect_raises(Hotdish::CLI::UsageError) { A.import([] of String) }
    expect_raises(Hotdish::CLI::UsageError, /recovery-kit/) { A.import(["--from-s3"]) }
    A.setting(["set", "host.bridge", "br0"]).value.should eq("br0")
    expect_raises(Hotdish::CLI::UsageError) { A.setting(["get", "x"]) }
  end

  it "parses login and upgrade" do
    A.login(["https://panel", "--token-stdin"]).token_stdin.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.login([] of String) }
    options = A.upgrade(["--check", "--version", "v1.2.3", "--force", "--allow-downgrade"])
    options.check.should be_true
    options.version.should eq("v1.2.3")
    options.force.should be_true
    options.allow_downgrade.should be_true
    expect_raises(Hotdish::CLI::UsageError, /isn't an option here/) { A.upgrade(["--github-token", "ghp_x"]) }
  end

  it "parses vm create with every flag" do
    options = A.vm_create(["web01", "--cpu", "2", "--ram", "4G", "--disk", "40G", "--ip", "10.0.0.5", "--image", "ubuntu-24.04", "--script", "rails", "--host", "pv1", "--no-baseline", "--unprotected", "--wait", "--json"])
    options.name.should eq("web01")
    options.vcpus.should eq(2)
    options.ram_mb.should eq(4096)
    options.disk_gb.should eq(40)
    options.address.should eq("10.0.0.5")
    options.image.should eq("ubuntu-24.04")
    options.scripts.should eq(["rails"])
    options.host.should eq("pv1")
    options.baseline.should be_false
    options.protected.should be_false
    options.wait.should be_true
    options.json.should be_true
  end

  it "defaults vm create and treats --ip auto as nil" do
    options = A.vm_create(["web01", "--ip", "auto"])
    options.address.should be_nil
    options.vcpus.should be_nil
    options.baseline.should be_true
    options.protected.should be_true
    options.wait.should be_false
  end

  it "validates vm names and sizes" do
    expect_raises(Hotdish::CLI::UsageError, /valid vm name/) { A.vm_create(["Web_01"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_create([] of String) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_create(["web01", "--cpu", "zero"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_create(["web01", "--ram", "big"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_create(["web01", "extra"]) }
  end

  it "parses vm power commands" do
    stop = A.vm_power("stop", ["web01", "--force", "--wait"])
    stop.action.should eq("stop")
    stop.force.should be_true
    stop.wait.should be_true
    A.vm_power("delete", ["web01", "--yes"]).yes.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.vm_power("start", ["web01", "--force"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_power("start", [] of String) }
  end

  it "parses vm resize" do
    options = A.vm_resize(["web01", "--cpu", "4", "--ram", "8G", "--disk", "80G", "--restart"])
    options.vcpus.should eq(4)
    options.ram_mb.should eq(8192)
    options.disk_gb.should eq(80)
    options.restart.should be_true
    expect_raises(Hotdish::CLI::UsageError, /at least one/) { A.vm_resize(["web01"]) }
  end

  it "parses vm config" do
    shown = A.vm_config(["web01"])
    shown.cpu_mode.should be_nil
    shown.watchdog.should be_nil
    shown.autostart.should be_nil
    options = A.vm_config(["web01", "--cpu-model", "host-passthrough", "--watchdog", "on", "--autostart", "off", "--json"])
    options.cpu_mode.should eq("host-passthrough")
    options.watchdog.should eq(true)
    options.autostart.should eq(false)
    options.json.should be_true
    expect_raises(Hotdish::CLI::UsageError, /host-model or host-passthrough/) { A.vm_config(["web01", "--cpu-model", "max"]) }
    expect_raises(Hotdish::CLI::UsageError, /on or off/) { A.vm_config(["web01", "--watchdog", "maybe"]) }
  end

  it "parses a numa node for vm config" do
    options = A.vm_config(["web01", "--numa-node", "1", "--numa-strict", "on"])
    options.numa_node.should eq("1")
    options.numa_strict.should eq(true)
    A.vm_config(["web01", "--numa-node", "ANY"]).numa_node.should eq("any")
    A.vm_config(["web01"]).numa_node.should be_nil
    expect_raises(Hotdish::CLI::UsageError, /any or a node number/) { A.vm_config(["web01", "--numa-node", "socket0"]) }
    expect_raises(Hotdish::CLI::UsageError, /on or off/) { A.vm_config(["web01", "--numa-strict", "maybe"]) }
  end

  it "parses vm dns" do
    A.vm_dns(["web01"]).servers.should be_empty
    options = A.vm_dns(["web01", "1.1.1.1", "2606:4700:4700::1111", "--wait"])
    options.servers.should eq(["1.1.1.1", "2606:4700:4700::1111"])
    options.wait.should be_true
    A.vm_dns(["web01", "--range"]).range.should be_true
    expect_raises(Hotdish::CLI::UsageError, /not both/) { A.vm_dns(["web01", "1.1.1.1", "--range"]) }
  end

  it "parses vm restart" do
    now = A.vm_restart(["web01", "--wait"])
    now.at.should be_nil
    now.wait.should be_true
    A.vm_restart(["web01", "--at", "2026-12-06 03:00"]).at.should eq("2026-12-06T03:00")
    A.vm_restart(["web01", "--cancel"]).cancel.should be_true
    expect_raises(Hotdish::CLI::UsageError, /can't be used together/) { A.vm_restart(["web01", "--at", "2026-12-06 03:00", "--cancel"]) }
  end

  it "parses vm ip" do
    options = A.vm_ip(["web01", "10.0.0.9"])
    options.address.should eq("10.0.0.9")
    expect_raises(Hotdish::CLI::UsageError) { A.vm_ip(["web01"]) }
    options.family.should be_nil
  end

  it "parses ipv6 for vm ip and vm create" do
    A.vm_ip(["web01", "2001:db8::9"]).family.should eq(6)
    random = A.vm_ip(["web01", "auto-ipv6"])
    random.address.should eq("auto")
    random.family.should eq(6)
    options = A.vm_create(["web01", "--ipv6", "2001:db8::9", "--only-ipv6"])
    options.address6.should eq("2001:db8::9")
    options.ip_version.should eq("ipv6")
    A.vm_create(["web01", "--only-ipv4"]).ip_version.should eq("ipv4")
    A.vm_create(["web01", "--ipv6", "auto"]).address6.should be_nil
    A.vm_create(["web01"]).ip_version.should be_nil
  end

  it "parses vm exec with and without quoting" do
    A.vm_exec(["web01", "--", "uptime"]).command.should eq("uptime")
    A.vm_exec(["web01", "--", "ls -la | wc -l"]).command.should eq("ls -la | wc -l")
    A.vm_exec(["web01", "--", "ls", "my dir"]).command.should eq("ls 'my dir'")
    A.vm_exec(["web01", "--json", "--", "id"]).json.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.vm_exec(["web01"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_exec(["--", "id"]) }
  end

  it "parses vm ssh and console" do
    A.vm_session("ssh", ["web01"]).name.should eq("web01")
    expect_raises(Hotdish::CLI::UsageError) { A.vm_session("console", [] of String) }
  end

  it "parses vm rescue" do
    parsed = A.vm_rescue(["enter", "web01", "--stop", "--wait"])
    {parsed.action, parsed.name, parsed.stop, parsed.wait, parsed.json}.should eq({"enter", "web01", true, true, false})
    A.vm_rescue(["show", "web01", "--json"]).json.should be_true
    A.vm_rescue(["leave", "web01"]).stop.should be_false
    expect_raises(Hotdish::CLI::UsageError, /--stop only goes with enter/) { A.vm_rescue(["leave", "web01", "--stop"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_rescue(["fix", "web01"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_rescue(["enter"]) }
  end

  it "parses vm disk" do
    A.vm_disk(["list", "web01"]).should eq(Hotdish::CLI::Args::VMDisk.new("list", "web01", nil, nil, false, false))
    A.vm_disk(["add", "web01", "data", "--size", "50G"]).should eq(Hotdish::CLI::Args::VMDisk.new("add", "web01", "data", 50_i64, false, false))
    A.vm_disk(["grow", "web01", "data", "--size", "1T", "--json"]).size_gb.should eq(1024)
    A.vm_disk(["remove", "web01", "data", "--yes"]).yes.should be_true
    A.vm_disk(["format", "web01", "data"]).action.should eq("format")
    expect_raises(Hotdish::CLI::UsageError, /needs --size/) { A.vm_disk(["add", "web01", "data"]) }
    expect_raises(Hotdish::CLI::UsageError, /--size only goes with add and grow/) { A.vm_disk(["format", "web01", "data", "--size", "5G"]) }
    expect_raises(Hotdish::CLI::UsageError, /--yes is only for remove/) { A.vm_disk(["grow", "web01", "data", "--size", "5G", "--yes"]) }
    expect_raises(Hotdish::CLI::UsageError, /isn't a valid disk name/) { A.vm_disk(["add", "web01", "My_Disk", "--size", "5G"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_disk(["wipe", "web01", "data"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_disk(["remove", "web01"]) }
  end

  it "parses backup commands" do
    A.backup_now(["web01", "--wait"]).wait.should be_true
    A.backup_list(["web01", "--json"]).json.should be_true
    restore = A.backup_restore(["12", "--as", "web02", "--wait"])
    restore.id.should eq(12)
    restore.as_name.should eq("web02")
    restore.in_place.should be_false
    in_place = A.backup_restore(["12", "--in-place", "--confirm", "web01"])
    in_place.in_place.should be_true
    in_place.confirm.should eq("web01")
    A.backup_restore(["12", "--in-place"]).confirm.should be_nil
    moved = A.backup_restore(["12", "--as", "web02", "--host", "rack", "--address", "10.2.0.5"])
    moved.host.should eq("rack")
    moved.address.should eq("10.2.0.5")
    restore.host.should be_nil
    expect_raises(Hotdish::CLI::UsageError, /only go with --as/) { A.backup_restore(["12", "--in-place", "--host", "rack"]) }
    expect_raises(Hotdish::CLI::UsageError, /choose a restore/) { A.backup_restore(["12"]) }
    expect_raises(Hotdish::CLI::UsageError, /pick one/) { A.backup_restore(["12", "--as", "web02", "--in-place"]) }
    expect_raises(Hotdish::CLI::UsageError, /--confirm only goes/) { A.backup_restore(["12", "--as", "web02", "--confirm", "web01"]) }
    expect_raises(Hotdish::CLI::UsageError, /backup id/) { A.backup_restore(["abc", "--in-place"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.backup_restore(["12", "--as", "Bad Name"]) }
  end

  it "parses list commands" do
    A.vm_list(["--json"]).json.should be_true
    A.ip_list([] of String).json.should be_false
    A.host_list(["--json"]).json.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.host_list(["x"]) }
  end

  it "parses host set" do
    options = A.host_set(["pv1", "--new-vms", "off"])
    options.name.should eq("pv1")
    options.new_vms.should be_false
    A.host_set(["pv1", "--new-vms", "ON", "--json"]).new_vms.should be_true
    expect_raises(Hotdish::CLI::UsageError, /--new-vms off/) { A.host_set(["pv1"]) }
    expect_raises(Hotdish::CLI::UsageError, /on or off/) { A.host_set(["pv1", "--new-vms", "maybe"]) }
    A.host_set(["pv1", "--new-vms", "yes"]).new_vms.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.host_set(["--new-vms", "off"]) }
    defaults = A.host_set(["pv1", "--return-memory", "off", "--cpu-model", "host-passthrough"])
    defaults.new_vms.should be_nil
    defaults.return_memory.should be_false
    defaults.cpu_mode.should eq("host-passthrough")
    A.host_set(["pv1", "--cpu-model", "default"]).cpu_mode.should eq("default")
    expect_raises(Hotdish::CLI::UsageError, /host-model, host-passthrough or default/) { A.host_set(["pv1", "--cpu-model", "max"]) }
    A.vm_config(["web01", "--return-memory", "on"]).return_memory.should be_true
  end

  it "parses host join-command" do
    plain = A.host_join_command([] of String)
    plain.name.should be_nil
    plain.tailscale.should be_true
    plain.bridge.should be_false
    options = A.host_join_command(["--name", "rack2", "--no-tailscale", "--bridge", "--json"])
    options.name.should eq("rack2")
    options.tailscale.should be_false
    options.bridge.should be_true
    options.json.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.host_join_command(["rack2"]) }
  end

  it "parses agent make-bridge" do
    A.make_bridge([] of String).existing.should be_false
    A.make_bridge(["--existing"]).existing.should be_true
    expect_raises(Hotdish::CLI::UsageError) { A.make_bridge(["br0"]) }
  end

  it "parses audit" do
    A.audit([] of String).since.should eq("24h")
    options = A.audit(["--since", "7d", "--limit", "20"])
    options.since.should eq("7d")
    options.limit.should eq(20)
    expect_raises(Hotdish::CLI::UsageError, /--since takes a span like/) { A.audit(["--since", "yesterday"]) }
  end

  it "turns -h into a help request" do
    expect_raises(Hotdish::CLI::HelpRequested, /usage: hotdish vm create/) { A.vm_create(["-h"]) }
  end
end
