require "../spec_helper"
require "../../src/hotdish/cli/rows"

describe Hotdish::CLI::Rows do
  it "renders the vm list from the panel's json" do
    json = JSON.parse(%({"vms":[{"name":"web01","status":"running","ip_address":"10.0.0.5","tailscale_ip":null,"vcpus":2,"ram_mb":4096,"disk_gb":40,"host_name":"local"}]}))
    lines = Hotdish::CLI::Rows.vms(json).lines
    lines.first.should start_with("name")
    lines.last.should eq("web01  running  10.0.0.5  -     -          2    4 GB  40 GB  local  -")
    dual = JSON.parse(%({"vms":[{"name":"web01","status":"running","ip_address":null,"ipv6_address":"2001:db8::9","vcpus":2,"ram_mb":4096,"disk_gb":40,"host_name":"local"}]}))
    Hotdish::CLI::Rows.vms(dual).lines.last.should contain("2001:db8::9")
  end

  it "finds lists under any key or at the top" do
    Hotdish::CLI::Rows.list(JSON.parse(%([{"a":1}])), "x").size.should eq(1)
    Hotdish::CLI::Rows.list(JSON.parse(%({"other":[{"a":1},{"a":2}]})), "x").size.should eq(2)
    Hotdish::CLI::Rows.list(JSON.parse(%({"nothing":1})), "x").size.should eq(0)
  end

  it "renders backups and audit rows" do
    backups = JSON.parse(%({"backups":[{"id":3,"kind":"scheduled","status":"succeeded","size_bytes":1073741824,"duration_ms":90000,"started_at":1700000000}]}))
    line = Hotdish::CLI::Rows.backups(backups).lines.last
    line.should contain("scheduled")
    line.should contain("1 GB")
    line.should contain("1m30s")
    audit = JSON.parse(%({"entries":[{"ts":1700000000,"actor":"josh","action":"vm.create","target":"web01","result":"ok"}]}))
    Hotdish::CLI::Rows.audit(audit).lines.last.should contain("josh   vm.create  web01   ok")
    from = JSON.parse(%({"entries":[{"ts":1700000000,"actor":"josh","action":"vm.create","target":"web01","result":"ok","source_ip":"203.0.113.9"}]}))
    table = Hotdish::CLI::Rows.audit(from)
    table.lines.first.should contain("from")
    table.lines.last.should contain("203.0.113.9")
  end

  it "renders the ip pool" do
    json = JSON.parse(%({"ips":[{"address":"10.0.0.5","state":"used","vm_id":1,"vm":"web01","subnet_id":1,"subnet":"10.0.0.0/24"}],"free_count":9}))
    Hotdish::CLI::Rows.addresses(json).lines.last.should eq("10.0.0.5  used   web01  10.0.0.0/24")
  end

  it "shows host state from either status or online" do
    json = JSON.parse(%({"hosts":[{"id":1,"name":"local","online":true},{"id":2,"name":"pv1","status":"offline"}]}))
    lines = Hotdish::CLI::Rows.hosts(json).lines
    lines[1].should contain("online")
    lines[2].should contain("offline")
  end

  it "prints a vm's config, what waits for a restart and when it restarts" do
    json = JSON.parse(%({"config":{"saved":{"vcpus":2,"ram_mb":2048,"cpu_mode":"host-passthrough","watchdog":true},"running":null,"autostart":false,"kvm":true},"pending":{"changes":[{"key":"cpu_mode","label":"CPU model","before":"Like the server's CPU","after":"Exactly the server's CPU"}],"checked_at":1},"restart":{"vm_id":1,"run_at":1800000000,"actor":"josh","created_at":1},"dns":{"override":["9.9.9.9"],"servers":["9.9.9.9"]}}))
    lines = Hotdish::CLI::Rows.vm_config("web01", json).lines
    lines[0].should eq("cpu model for web01: host-passthrough")
    lines.should contain("watchdog: on")
    lines.should contain("start with the host: no")
    lines.should contain("dns servers for web01: 9.9.9.9 (set on this vm)")
    lines.should contain("cpu model: Like the server's CPU now, Exactly the server's CPU after the restart")
    lines.last.should contain("set by josh")
    lines.none? { |line| line.starts_with?(" ") }.should be_true
  end

  it "prints where a vm's cpus are pinned" do
    json = JSON.parse(%({"config":{"saved":{"vcpus":2,"ram_mb":2048,"cpu_mode":"host-model"},"running":null,"autostart":true,"kvm":true},"pending":{"changes":[],"checked_at":1},"restart":null,"dns":{"override":null,"servers":[]},"placement":{"node":1,"strict":true,"custom":false,"label":"Node 1, CPUs 16-31, memory only from node 1"}}))
    Hotdish::CLI::Rows.vm_config("web01", json).lines.should contain("cpu placement: node 1, cpus 16-31, memory only from node 1")
  end

  it "says when nothing waits and the dns comes from the address range" do
    json = JSON.parse(%({"config":{"saved":{"vcpus":2,"ram_mb":2048,"cpu_mode":"maximum"},"running":null,"autostart":true,"kvm":false},"pending":{"changes":[],"checked_at":1},"restart":null,"dns":{"override":null,"servers":[]}}))
    text = Hotdish::CLI::Rows.vm_config("web01", json)
    text.should contain("no kvm")
    text.should contain("nothing is waiting on a restart")
    text.should contain("dns servers for web01: none (from the address range)")
  end
end
