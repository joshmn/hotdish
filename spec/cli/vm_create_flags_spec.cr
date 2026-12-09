require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

private record SeenRequest, path : String, body : JSON::Any?

private def with_panel(&)
  seen = [] of SeenRequest
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end)
    seen << SeenRequest.new(context.request.path, raw && !raw.empty? ? JSON.parse(raw) : nil)
    context.response.content_type = "application/json"
    context.response.status_code = 202
    context.response.print(%({"job":{"id":9},"vm":{"name":"web01"}}))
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

describe "vm create ssh keys, firewalls, private networks and scripts" do
  it "reads each repeatable flag in order" do
    options = Hotdish::CLI::Args.vm_create(["web01", "--ssh-key", "laptop", "--ssh-key", "desktop", "--firewall", "web", "--firewall", "ssh", "--private-network", "backend", "--script", "10-docker", "--script", "20-node"])
    options.ssh_keys.should eq(["laptop", "desktop"])
    options.firewalls.should eq(["web", "ssh"])
    options.private_networks.should eq(["backend"])
    options.scripts.should eq(["10-docker", "20-node"])
  end

  it "leaves them empty and the key list unset when they aren't given" do
    options = Hotdish::CLI::Args.vm_create(["web01"])
    options.ssh_keys.should be_nil
    options.firewalls.should be_empty
    options.private_networks.should be_empty
    options.scripts.should be_empty
  end

  it "turns off every ssh key with --no-ssh-keys and refuses mixing it with --ssh-key" do
    Hotdish::CLI::Args.vm_create(["web01", "--no-ssh-keys"]).ssh_keys.should eq([] of String)
    expect_raises(Hotdish::CLI::UsageError, /not both/) { Hotdish::CLI::Args.vm_create(["web01", "--ssh-key", "laptop", "--no-ssh-keys"]) }
  end

  it "needs a name after each flag and shows them in the usage text" do
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_create(["web01", "--ssh-key"]) }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_create(["web01", "--firewall"]) }
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.vm_create(["web01", "--private-network"]) }
    expect_raises(Hotdish::CLI::HelpRequested, /--ssh-key name.*--firewall name.*--private-network name.*--script name/) { Hotdish::CLI::Args.vm_create(["-h"]) }
  end

  it "sends them as name lists in the request body" do
    with_panel do |seen|
      run(["vm", "create", "web01", "--ssh-key", "laptop", "--ssh-key", "desktop", "--firewall", "web", "--private-network", "backend", "--script", "10-docker", "--script", "20-node", "--host", "pv1"]).should eq(0)
      body = seen.last.body.as(JSON::Any)
      seen.last.path.should eq("/api/v1/vms")
      body["ssh_keys"].as_a.map(&.as_s).should eq(["laptop", "desktop"])
      body["firewalls"].as_a.map(&.as_s).should eq(["web"])
      body["private_networks"].as_a.map(&.as_s).should eq(["backend"])
      body["scripts"].as_a.map(&.as_s).should eq(["10-docker", "20-node"])
      body["host"].as_s.should eq("pv1")
    end
  end

  it "leaves the keys out of the body unless asked and sends an empty list for --no-ssh-keys" do
    with_panel do |seen|
      run(["vm", "create", "web01"]).should eq(0)
      body = seen.last.body.as(JSON::Any)
      ["ssh_keys", "firewalls", "private_networks", "scripts", "script"].each { |key| body.as_h.has_key?(key).should be_false }
      run(["vm", "create", "web02", "--no-ssh-keys"]).should eq(0)
      seen.last.body.as(JSON::Any)["ssh_keys"].as_a.should be_empty
    end
  end
end
