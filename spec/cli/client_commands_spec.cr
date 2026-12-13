require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

record Seen, method : String, path : String, query : String?, body : JSON::Any?

private def with_panel(&)
  seen = [] of Seen
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end)
    body = raw && !raw.empty? ? JSON.parse(raw) : nil
    seen << Seen.new(context.request.method, context.request.path, context.request.query, body)
    context.response.content_type = "application/json"
    context.response.status_code = 202 if context.request.method == "POST"
    context.response.print(%({"job":{"id":9},"vms":[],"hosts":[],"ips":[],"free_count":0,"backups":[],"entries":[]}))
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  ENV["HOTDISH_URL"] = "http://127.0.0.1:#{address.port}"
  ENV["HOTDISH_TOKEN"] = "tok"
  begin
    yield seen
  ensure
    ENV.delete("HOTDISH_URL")
    ENV.delete("HOTDISH_TOKEN")
    server.close
  end
end

private def run(argv : Array(String)) : Int32
  CLISupport.capture { Hotdish::CLI.execute(argv) }[0]
end

describe Hotdish::CLI::ClientCommands do
  it "creates a vm with the fields the api expects" do
    with_panel do |seen|
      run(["vm", "create", "web01", "--cpu", "2", "--ram", "4G", "--disk", "40G", "--ip", "10.0.0.5", "--image", "ubuntu-24.04", "--script", "rails", "--host", "pv1", "--no-baseline", "--unprotected"]).should eq(0)
      request = seen.last
      request.method.should eq("POST")
      request.path.should eq("/api/v1/vms")
      body = request.body.as(JSON::Any)
      body["name"].as_s.should eq("web01")
      body["vcpus"].as_i.should eq(2)
      body["ram_mb"].as_i.should eq(4096)
      body["disk_gb"].as_i.should eq(40)
      body["address"].as_s.should eq("10.0.0.5")
      body["image"].as_s.should eq("ubuntu-24.04")
      body["scripts"].as_a.map(&.as_s).should eq(["rails"])
      body["host"].as_s.should eq("pv1")
      body["baseline"].as_bool.should be_false
      body["protected"].as_bool.should be_false
    end
  end

  it "sends power actions to their own paths" do
    with_panel do |seen|
      run(["vm", "start", "web01"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/start")
      run(["vm", "stop", "web01"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/stop")
      run(["vm", "stop", "web01", "--force"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/force-off")
      run(["vm", "reboot", "web01"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/reboot")
    end
  end

  it "confirms a delete with the vm name" do
    with_panel do |seen|
      run(["vm", "delete", "web01", "--yes"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/delete")
      seen.last.body.as(JSON::Any)["confirm_name"].as_s.should eq("web01")
    end
  end

  it "sends resize and ip changes" do
    with_panel do |seen|
      run(["vm", "resize", "web01", "--cpu", "4", "--ram", "8G", "--disk", "80G", "--restart"]).should eq(0)
      body = seen.last.body.as(JSON::Any)
      seen.last.path.should eq("/api/v1/vms/web01/resize")
      body["vcpus"].as_i.should eq(4)
      body["ram_mb"].as_i.should eq(8192)
      body["disk_gb"].as_i.should eq(80)
      body["restart"].as_bool.should be_true
      run(["vm", "ip", "web01", "10.0.0.9"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/ip")
      seen.last.body.as(JSON::Any)["address"].as_s.should eq("10.0.0.9")
    end
  end

  it "runs a command in a vm" do
    with_panel do |seen|
      run(["vm", "exec", "web01", "--json", "--", "uptime"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/exec")
      seen.last.body.as(JSON::Any)["command"].as_s.should eq("uptime")
    end
  end

  it "starts a backup and lists backups" do
    with_panel do |seen|
      run(["backup", "now", "web01"]).should eq(0)
      seen.last.method.should eq("POST")
      seen.last.path.should eq("/api/v1/vms/web01/backups")
      run(["backup", "list", "web01"]).should eq(0)
      seen.last.method.should eq("GET")
      seen.last.path.should eq("/api/v1/vms/web01/backups")
    end
  end

  it "restores a backup as a new vm" do
    with_panel do |seen|
      run(["backup", "restore", "12", "--as", "web02"]).should eq(0)
      seen.last.path.should eq("/api/v1/backups/12/restore")
      body = seen.last.body.as(JSON::Any)
      body["mode"].as_s.should eq("new")
      body["as"].as_s.should eq("web02")
      body.as_h.has_key?("confirm").should be_false
    end
  end

  it "restores in place only with the vm name" do
    with_panel do |seen|
      run(["backup", "restore", "12", "--in-place", "--confirm", "web01"]).should eq(0)
      body = seen.last.body.as(JSON::Any)
      body["mode"].as_s.should eq("in_place")
      body["confirm"].as_s.should eq("web01")
      body.as_h.has_key?("as").should be_false
    end
  end

  it "refuses an in place restore without a confirmation and a terminal" do
    with_panel do |seen|
      before = seen.size
      run(["backup", "restore", "12", "--in-place"]).should eq(1) unless STDIN.tty?
      seen.size.should eq(before)
      run(["backup", "restore", "12"]).should eq(2)
      run(["backup", "restore", "12", "--as", "web02", "--in-place"]).should eq(2)
      seen.size.should eq(before)
    end
  end

  it "reads lists and the audit log" do
    with_panel do |seen|
      run(["ip", "list"]).should eq(0)
      seen.last.path.should eq("/api/v1/ips")
      run(["host", "list"]).should eq(0)
      seen.last.path.should eq("/api/v1/hosts")
      run(["vm", "list"]).should eq(0)
      seen.last.path.should eq("/api/v1/vms")
      run(["audit", "--since", "7d", "--limit", "5"]).should eq(0)
      seen.last.path.should eq("/api/v1/audit")
      seen.last.query.as(String).should contain("since=7d")
      seen.last.query.as(String).should contain("limit=5")
    end
  end
end

describe "host set" do
  it "turns new vms off and on for a host" do
    with_panel do |seen|
      run(["host", "set", "local", "--new-vms", "off"]).should eq(0)
      seen.last.method.should eq("PATCH")
      seen.last.path.should eq("/api/v1/hosts/local")
      seen.last.body.as(JSON::Any)["accepts_new_vms"].as_bool.should be_false
      run(["host", "set", "local", "--new-vms", "on"]).should eq(0)
      seen.last.body.as(JSON::Any)["accepts_new_vms"].as_bool.should be_true
      run(["host", "set", "local"]).should eq(2)
      run(["host", "set", "local", "--new-vms", "maybe"]).should eq(2)
      run(["host", "nope"]).should eq(2)
    end
  end

  it "sends the new vm defaults, with default as an empty cpu model" do
    with_panel do |seen|
      run(["host", "set", "local", "--return-memory", "off", "--cpu-model", "host-passthrough"]).should eq(0)
      body = seen.last.body.as(JSON::Any)
      body["return_memory"].as_bool.should be_false
      body["cpu_mode"].as_s.should eq("host-passthrough")
      body["accepts_new_vms"]?.should be_nil
      run(["host", "set", "local", "--cpu-model", "default"]).should eq(0)
      seen.last.body.as(JSON::Any)["cpu_mode"].as_s.should eq("")
    end
  end
end

describe "vm exec exit codes" do
  it "passes the guest exit code through" do
    Hotdish::CLI::ClientCommands.exec_exit_code(JSON.parse(%({"exit_code":3})), true).should eq(3)
    Hotdish::CLI::ClientCommands.exec_exit_code(JSON.parse(%({"exit_code":0})), true).should eq(0)
  end

  it "reports a timeout" do
    Hotdish::CLI::ClientCommands.exec_exit_code(JSON.parse(%({"exit_code":0,"timed_out":true})), true).should eq(124)
    Hotdish::CLI::ClientCommands.exec_exit_code(JSON.parse(%({"exit_code":137,"timed_out":true})), true).should eq(137)
  end
end

describe "one line answers" do
  it "prints them without saying there's nothing to show" do
    json = JSON.parse("{}")
    _, text = CLISupport.capture { Hotdish::CLI::ClientCommands.show(json, false) { |_body| "web01 has no extra disks" } }
    text.should eq("web01 has no extra disks\n")
  end
end
