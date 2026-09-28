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
end
