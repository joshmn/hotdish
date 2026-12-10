require "./remote_helper"

private def connection_request(transport : Hotdish::Remote::Transport) : Hotdish::Remote::Protocol::Request
  text = transport.receive(2.seconds) || raise Hotdish::Remote::Transport::Closed.new("connection closed before its request")
  Hotdish::Remote::Protocol.parse(text).as(Hotdish::Remote::Protocol::Request)
end

describe Hotdish::Remote::Connection do
  it "owns the session independently of the host's cached observations" do
    connection = Hotdish::Remote::Connection.new("rack")
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack", connection)
    local, remote = Hotdish::Remote::MemoryTransport.pair
    connection.attach(local, "1.2.3")
    host.agent_version.should eq("1.2.3")
    host.online?.should be_true
    now = 1000_i64
    host.clock = -> { now }
    stats = SpecSupport::TestHost.new(1_i64, "sample").host_stats
    host.update_live(Hotdish::Remote::Protocol::MetricLive.new(stats, [] of Hotdish::HostTypes::DomainStats, now))
    connection.disconnect
    host.online?.should be_false
    host.forgotten?.should be_true
    remote.closed?.should be_true
    host.host_stats.cpu_percent.should eq(stats.cpu_percent)
    expect_raises(Hotdish::Host::AgentUnavailable, "rack was removed from the panel") { host.list_domains }
  end

  it "keeps the same request ID isolated between connections" do
    first = Hotdish::Remote::Connection.new("first")
    second = Hotdish::Remote::Connection.new("second")
    first_local, first_remote = Hotdish::Remote::MemoryTransport.pair
    second_local, second_remote = Hotdish::Remote::MemoryTransport.pair
    first.attach(first_local)
    second.attach(second_local)
    first_result = Channel(JSON::Any).new(1)
    second_result = Channel(JSON::Any).new(1)
    spawn { first_result.send(first.request("journal", JSON.parse("null"), 2.seconds, "same")) }
    spawn { second_result.send(second.request("journal", JSON.parse("null"), 2.seconds, "same")) }
    connection_request(first_remote).id.should eq("same")
    connection_request(second_remote).id.should eq("same")
    second.complete(Hotdish::Remote::Protocol::Response.new("same", JSON.parse(%("second answer"))))
    second_result.receive.as_s.should eq("second answer")
    select
    when first_result.receive
      fail "another connection completed the first request"
    else
    end
    first.complete(Hotdish::Remote::Protocol::Response.new("same", JSON.parse(%("first answer"))))
    first_result.receive.as_s.should eq("first answer")
  ensure
    first.try(&.disconnect)
    second.try(&.disconnect)
  end

  it "ignores a replaced transport's detach while retaining the current session" do
    connection = Hotdish::Remote::Connection.new("rack")
    old_local, _old_remote = Hotdish::Remote::MemoryTransport.pair
    current_local, current_remote = Hotdish::Remote::MemoryTransport.pair
    connection.attach(old_local)
    connection.attach(current_local)
    old_local.closed?.should be_true
    connection.detach(old_local)
    connection.online?.should be_true
    result = Channel(JSON::Any).new(1)
    spawn { result.send(connection.request("journal", JSON.parse("null"), 2.seconds, "current")) }
    request = connection_request(current_remote)
    connection.complete(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(%("current answer"))))
    result.receive.as_s.should eq("current answer")
  ensure
    connection.try(&.disconnect)
  end

  it "wakes an outstanding request when the connection is forgotten" do
    connection = Hotdish::Remote::Connection.new("rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    connection.attach(local)
    result = Channel(Exception).new(1)
    spawn do
      connection.request("journal", JSON.parse("null"), 30.seconds)
    rescue error
      result.send(error)
    end
    connection_request(remote)
    connection.disconnect
    select
    when error = result.receive
      error.should be_a(Hotdish::Host::AgentUnavailable)
    when timeout(2.seconds)
      fail "disconnect left the request waiting for its deadline"
    end
  end
end
