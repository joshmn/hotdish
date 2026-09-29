require "./remote_helper"
require "./rigs"
require "../../src/hotdish/isos/rules"

describe "ISOs over the agent connection" do
  it "lists, downloads and sends upload chunks through the agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    remote = rig.remote
    remote.supports?("isos").should be_true
    remote.iso_folder("/srv/isos").files.map(&.name).should eq(["debian.iso"])
    data = Random::Secure.random_bytes(Hotdish::IsoRules::CHUNK_BYTES)
    remote.iso_upload_chunk("a" * 32, 8_i64, data).should eq(8_i64 + data.size)
    chunk = rig.agent.host.iso_chunks.last
    chunk[0].should eq("a" * 32)
    chunk[1].should eq(8)
    chunk[2].should eq(data)
    reporter = Hotdish::Jobs::MemoryReporter.new
    added = remote.download_iso(Hotdish::HostTypes::IsoDownload.new("/srv/isos", "x.iso", "https://example.com/x.iso"), reporter)
    added.sha256.should eq("cd" * 32)
    reporter.lines.any?(&.includes?("downloading x.iso")).should be_true
  end
end

describe "ISOs on an old agent" do
  it "refuses plainly without sending the ISO request" do
    host = Hotdish::Remote::RemoteHost.new(2_i64, "rack")
    local, remote = Hotdish::Remote::MemoryTransport.pair
    host.attach(local, "0.9.0")
    spawn do
      while text = local.receive
        frame = Hotdish::Remote::Protocol.parse(text)
        host.complete(frame) if frame.is_a?(Hotdish::Remote::Protocol::Response) || frame.is_a?(Hotdish::Remote::Protocol::ErrorFrame)
      end
    end
    methods = [] of String
    spawn do
      while text = remote.receive
        request = Hotdish::Remote::Protocol.parse(text).as(Hotdish::Remote::Protocol::Request)
        methods << request.method
        remote.send(Hotdish::Remote::Protocol::ErrorFrame.new("error", "unknown method #{request.method}", request.id))
      end
    end
    error = expect_raises(Hotdish::Host::Error) { host.iso_folder("/srv/isos") }
    error.message.not_nil!.should contain("its agent is too old to manage ISOs")
    spec = Hotdish::HostTypes::IsoInstallSpec.from_json(%({"name":"a","vcpus":1,"ram_mb":512,"disk_gb":5,"folder":"/srv/isos","iso":"a.iso","drivers_iso":null,"network":{"bridge":"br0","mac":"52:54:00:00:00:01","address":"10.0.0.2","prefix":24,"gateway":"10.0.0.1","dns":[]},"firmware":"uefi","osinfo":"generic","windows":false,"tpm":false,"virt_type":"kvm"}))
    expect_raises(Hotdish::Host::Error, /agent is too old/) { host.provision_iso(spec, Hotdish::Jobs::MemoryReporter.new) }
    methods.should eq(["features"])
  end
end
