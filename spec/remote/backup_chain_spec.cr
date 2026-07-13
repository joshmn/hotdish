require "./remote_helper"

private def chain_answer(controller : Hotdish::Remote::Transport, id : String) : Hotdish::Remote::Protocol::Response | Hotdish::Remote::Protocol::ErrorFrame
  10.times do
    frame = SpecSupport.read_frame(controller)
    case frame
    when Hotdish::Remote::Protocol::Response   then return frame if frame.id == id
    when Hotdish::Remote::Protocol::ErrorFrame then return frame if frame.id == id
    end
  end
  raise "no answer for #{id}"
end

private def chain_request(chain : Array(Hotdish::HostTypes::ChainPiece)) : Hotdish::HostTypes::RestoreRequest
  keys = Hotdish::HostTypes::S3Target.new("e", "r", "b", "p", "AK", "SK", false)
  Hotdish::HostTypes::RestoreRequest.new(Hotdish::HostTypes::RestoreMode::InPlace, "web01", "web01", "p/web01/20261202T030000Z-2/", keys, "AGE", nil, 1, 512_i64, "x", "kvm", "abc", 10_i64, 20_i64, 30_i64, nil, chain)
end

private def piece : Hotdish::HostTypes::ChainPiece
  Hotdish::HostTypes::ChainPiece.new("p/web01/20261201T030000Z-1/", "a" * 64, 10_i64, 20_i64, 30_i64)
end

describe "backup chains over the agent connection" do
  it "sends an incremental restore as restore_chain and says to update an agent that doesn't know it" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local)
    spawn do
      while text = local.receive
        frame = Hotdish::Remote::Protocol.parse(text)
        host.complete(frame) if frame.is_a?(Hotdish::Remote::Protocol::Response) || frame.is_a?(Hotdish::Remote::Protocol::ErrorFrame)
      end
    end
    seen = Channel(Hotdish::Remote::Protocol::Request).new(8)
    spawn do
      answers = [
        Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method restore_chain", ""),
        nil,
        Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method backup_chains_ready", ""),
        "true",
      ]
      answers.each do |answer|
        request = Hotdish::Remote::Protocol.parse(remote.receive(2.seconds).not_nil!).as(Hotdish::Remote::Protocol::Request)
        seen.send(request)
        case answer
        when Hotdish::Remote::Protocol::ErrorFrame then remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", answer.message, request.id))
        when String                                then remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse(answer)))
        else                                            remote.send(Hotdish::Remote::Protocol::Response.new(request.id, JSON.parse("null")))
        end
      end
    end
    expect_raises(Hotdish::Host::Error, "update rack first, its agent is too old to restore a backup that builds on earlier backups") do
      host.restore(chain_request([piece]), Hotdish::Jobs::MemoryReporter.new)
    end
    sent = seen.receive
    sent.method.should eq("restore_chain")
    sent.params["request"]["chain"][0]["object_prefix"].as_s.should eq(piece.object_prefix)
    host.restore(chain_request([] of Hotdish::HostTypes::ChainPiece), Hotdish::Jobs::MemoryReporter.new)
    seen.receive.method.should eq("restore")
    host.backup_chains?.should be_false
    seen.receive.method.should eq("backup_chains_ready")
    host.backup_chains?.should be_true
  end

  it "has the agent say whether its host can chain backups and run restore_chain only for a chain" do
    rig = SpecSupport::AgentRig.new
    controller = rig.connect
    SpecSupport.read_frame(controller)
    controller.send(Hotdish::Remote::Protocol.request("backup_chains_ready", nil, "ready"))
    chain_answer(controller, "ready").as(Hotdish::Remote::Protocol::Response).result.as_bool.should eq(rig.host.backup_chains?)
    controller.send(Hotdish::Remote::Protocol.request("restore_chain", {job_id: 60_i64, request: chain_request([] of Hotdish::HostTypes::ChainPiece)}, "flat"))
    chain_answer(controller, "flat").as(Hotdish::Remote::Protocol::ErrorFrame).message.should contain("without the earlier backups")
    rig.host.restores.should be_empty
    controller.send(Hotdish::Remote::Protocol.request("restore_chain", {job_id: 61_i64, request: chain_request([piece])}, "chain"))
    chain_answer(controller, "chain").should be_a(Hotdish::Remote::Protocol::Response)
    rig.host.restores.size.should eq(1)
    rig.host.restores.first.chain.should eq([piece])
  end
end
