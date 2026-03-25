require "./remote_helper"

alias RProtocol = Hotdish::Remote::Protocol

def read_request(transport : Hotdish::Remote::Transport) : RProtocol::Request
  RProtocol.parse(transport.receive(2.seconds).not_nil!).as(RProtocol::Request)
end

describe Hotdish::Remote::RemoteHost do
  it "correlates concurrent responses that arrive out of order" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    spawn do
      requests = 3.times.map { read_request(remote) }.to_a
      requests.reverse_each do |request|
        text = "answer to #{request.params["name"].as_s}"
        remote.send(RProtocol::Response.new(request.id, JSON.parse(text.to_json)))
      end
    end
    spawn do
      while text = local.receive
        frame = RProtocol.parse(text)
        host.complete(frame) if frame.is_a?(RProtocol::Response) || frame.is_a?(RProtocol::ErrorFrame)
      end
    end
    results = Channel({String, String}).new(3)
    %w(a b c).each do |name|
      spawn { results.send({name, host.console_log(name)}) }
    end
    got = 3.times.map { results.receive }.to_a.to_h
    got.should eq({"a" => "answer to a", "b" => "answer to b", "c" => "answer to c"})
  end

  it "sends a restore with links as restore_urls, without keys, and tells you to update an old agent" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    spawn do
      while text = local.receive
        frame = RProtocol.parse(text)
        host.complete(frame) if frame.is_a?(RProtocol::Response) || frame.is_a?(RProtocol::ErrorFrame)
      end
    end
    seen = Channel(RProtocol::Request).new(8)
    spawn do
      request = read_request(remote)
      seen.send(request)
      remote.send(RProtocol::ErrorFrame.new("error", "unknown method restore_urls", request.id))
      request = read_request(remote)
      seen.send(request)
      remote.send(RProtocol::Response.new(request.id, JSON.parse("null")))
      request = read_request(remote)
      seen.send(request)
      remote.send(RProtocol::ErrorFrame.new("error", "unknown method restore_urls_ready", request.id))
      request = read_request(remote)
      seen.send(request)
      remote.send(RProtocol::Response.new(request.id, JSON.parse("true")))
    end
    urls = Hotdish::HostTypes::RestoreUrls.new({"manifest.json" => "https://bkt.example/p/manifest.json?X-Amz-Signature=abc"}, 1_i64)
    keyed = Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::AsNew, "web01", "web02", "p/", Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "AK", "SK", false), "AGE", nil, 1, 512_i64, "x", "kvm", "abc", 10_i64, 20_i64, 30_i64)
    linked = keyed.copy_with(s3: nil, urls: urls)
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old to restore a backup from another host") do
      host.restore(linked, Hotdish::Jobs::MemoryReporter.new)
    end
    sent = seen.receive
    sent.method.should eq("restore_urls")
    sent.params["request"]["s3"]?.should be_nil
    sent.params["request"]["urls"]["objects"]["manifest.json"].as_s.should contain("X-Amz-Signature")
    sent.params.to_json.should_not contain("SK")
    host.restore(keyed, Hotdish::Jobs::MemoryReporter.new)
    seen.receive.method.should eq("restore")
    host.restores_from_urls?.should be_false
    seen.receive.method.should eq("restore_urls_ready")
    host.restores_from_urls?.should be_true
  end

  it "raises AgentUnavailable straight away when offline" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    host.online?.should be_false
    expect_raises(Hotdish::Host::AgentUnavailable, /isn't connected/) { host.list_domains }
  end

  it "times out when the agent never answers" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, _remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    started = Time.instant
    expect_raises(Hotdish::Host::AgentUnavailable, /didn't answer/) do
      host.request("journal", JSON.parse(%({"lines":5})), 150.milliseconds)
    end
    (Time.instant - started).should be < 2.seconds
  end

  it "maps error frames to host exceptions" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    spawn do
      while text = local.receive
        frame = RProtocol.parse(text)
        host.complete(frame) if frame.is_a?(RProtocol::ErrorFrame)
      end
    end
    spawn do
      codes = %w(not_found agent_unavailable cancelled error)
      codes.each do |code|
        request = read_request(remote)
        remote.send(RProtocol::ErrorFrame.new(code, "boom #{code}", request.id))
      end
    end
    expect_raises(Hotdish::Host::NotFound, /boom/) { host.power("x", Hotdish::HostTypes::PowerAction::Start) }
    expect_raises(Hotdish::Host::AgentUnavailable, /boom/) { host.power("x", Hotdish::HostTypes::PowerAction::Start) }
    expect_raises(Hotdish::Jobs::Cancelled) { host.power("x", Hotdish::HostTypes::PowerAction::Start) }
    expect_raises(Hotdish::Host::Error, /boom error/) { host.power("x", Hotdish::HostTypes::PowerAction::Start) }
  end

  it "resends the same command id after the connection drops and comes back" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    first_local, first_remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(first_local)
    seen_ids = Channel(String).new(2)
    done = Channel(String).new(1)
    spawn { done.send(host.journal(3)) }
    first = read_request(first_remote)
    seen_ids.send(first.id)
    host.detach(first_local)
    first_remote.close
    second_local, second_remote = Hotdish::Remote::MemoryTransport.pair
    spawn do
      while text = second_local.receive
        frame = RProtocol.parse(text)
        host.complete(frame) if frame.is_a?(RProtocol::Response)
      end
    end
    host.attach(second_local)
    second = read_request(second_remote)
    second.id.should eq(first.id)
    second_remote.send(RProtocol::Response.new(second.id, JSON.parse(%("journal text"))))
    done.receive.should eq("journal text")
  end

  it "serves stats from the live cache while it is fresh" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    now = 1000_i64
    host.clock = -> { now }
    stats = SpecSupport::TestHost.new(1_i64, "x").host_stats
    host.update_live(RProtocol::MetricLive.new(stats, [] of Hotdish::HostTypes::DomainStats, now))
    host.host_stats.cpu_percent.should eq(12.5)
    host.domain_stats.should be_empty
    now = 1100_i64
    expect_raises(Hotdish::Host::AgentUnavailable) { host.host_stats }
  end

  it "forwards job events to the reporter given to a long call" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    reporter = Hotdish::Jobs::MemoryReporter.new
    spec = Hotdish::HostTypes::ProvisionSpec.from_json(%({"name":"web01","vcpus":1,"ram_mb":512,"disk_gb":5,"image":{"name":"i","path":"/p","osinfo":"o","family":"ubuntu","arch":"amd64","username":"u","guest_agent_package":"qemu-guest-agent"},"network":{"bridge":"br0","mac":"52:54:00:00:00:01","address":"10.0.0.2","prefix":24,"gateway":"10.0.0.1","dns":["1.1.1.1"]},"username":"u","ssh_keys":[],"hotdish_public_key":"k","tailscale_auth_key":null,"startup_scripts":[],"virt_type":"kvm"}))
    spawn do
      while text = local.receive
        frame = RProtocol.parse(text)
        case frame
        when RProtocol::Response then host.complete(frame)
        when RProtocol::Event
          host.apply_job_event(RProtocol::JobEvent.from_json(frame.payload.to_json))
        end
      end
    end
    spawn do
      request = read_request(remote)
      job_id = request.params["job_id"].as_i64
      remote.send(RProtocol.event(0_i64, "job", RProtocol::JobEvent.new("log", job_id, line: "hello from the agent")))
      remote.send(RProtocol.event(0_i64, "job", RProtocol::JobEvent.new("progress", job_id, progress: Hotdish::Jobs::Progress.new("create", 40.0))))
      sleep 50.milliseconds
      remote.send(RProtocol::Response.new(request.id, JSON.parse(%("uuid-1"))))
    end
    host.provision(spec, reporter).should eq("uuid-1")
    reporter.lines.should eq(["hello from the agent"])
    reporter.updates.first.percent.should eq(40.0)
  end
end
