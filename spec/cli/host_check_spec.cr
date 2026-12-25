require "../spec_helper"
require "./support/capture"
require "../../src/hotdish/cli/commands/host_check"

describe Hotdish::CLI::Commands::HostCheck do
  it "saves a check by name and returns an unsuccessful status for problems" do
    seen = [] of String
    server = HTTP::Server.new do |context|
      seen << "#{context.request.method} #{context.request.path}"
      context.response.print(%({"status":"warning","readings":[{"name":"RAM","value":"95% used","detail":"Low memory","status":"warning"}]}))
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    api = Hotdish::CLI::Client.new("http://127.0.0.1:#{address.port}", "test")
    command = Hotdish::CLI::Commands::HostCheck.new(Hotdish::CLI::Args.host_check(["rack"]))
    status, output = CLISupport.capture { command.call(api) }
    output.should contain("RAM  95% used")
    status.should eq(1)
    seen.should eq(["POST /api/v1/hosts/rack/health/check"])
    command = Hotdish::CLI::Commands::HostCheck.new(Hotdish::CLI::Args.host_check(["rack", "--json"]))
    _, json = CLISupport.capture { command.call(api) }
    JSON.parse(json)["status"].as_s.should eq("warning")
    expect_raises(Hotdish::CLI::UsageError) { Hotdish::CLI::Args.host_check([] of String) }
  ensure
    server.try(&.close)
  end
end
