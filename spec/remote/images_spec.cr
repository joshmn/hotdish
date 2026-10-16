require "./remote_helper"
require "./rigs"

module SpecSupport
  class TestHost < Hotdish::Host
    getter deleted_images = [] of String

    def list_images : Array(Hotdish::HostTypes::ImageFile)
      calls << "list_images"
      [Hotdish::HostTypes::ImageFile.new("noble.img", 600_i64, 1_i64, "ab" * 32, nil, "https://cloud-images.ubuntu.com/noble.img", "Tue, 02 Dec 2026 10:00:00 GMT", 2_i64)]
    end

    def fetch_image(image : Hotdish::HostTypes::ImageSpec, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::ImageFile
      calls << "fetch_image #{image.name} #{image.checksum}"
      reporter.log("downloading #{image.name}")
      Hotdish::HostTypes::ImageFile.new(File.basename(image.path), 700_i64, 3_i64, "cd" * 32)
    end

    def delete_image(file : String) : Nil
      deleted_images << file
    end
  end
end

describe "images over the agent connection" do
  it "lists, downloads and deletes through the agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    remote = rig.remote
    remote.supports?("images").should be_true
    listed = remote.list_images
    listed.map(&.file).should eq(["noble.img"])
    listed.first.published.should eq("Tue, 02 Dec 2026 10:00:00 GMT")
    reporter = Hotdish::Jobs::MemoryReporter.new
    spec = Hotdish::HostTypes::ImageSpec.new("custom-golden", "/var/lib/hotdish/host/images/custom-golden-0123456789ab.img", "linux2022", "almalinux", "amd64", "cloud-user", "qemu-guest-agent",
      source_url: "https://images.example.com/golden.qcow2", checksum: "sha256:#{"a" * 64}")
    fetched = remote.fetch_image(spec, reporter)
    fetched.file.should eq("custom-golden-0123456789ab.img")
    fetched.sha256.should eq("cd" * 32)
    reporter.lines.any?(&.includes?("downloading custom-golden")).should be_true
    rig.agent.host.calls.should contain("fetch_image custom-golden sha256:#{"a" * 64}")
    remote.delete_image("noble.img")
    rig.agent.host.deleted_images.should eq(["noble.img"])
  end
end

describe "images on an old agent" do
  it "refuses plainly without sending the image request" do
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
    error = expect_raises(Hotdish::Host::Error) { host.list_images }
    error.message.to_s.should eq("update rack first, its agent is too old to list, download or delete images")
    expect_raises(Hotdish::Host::Error, /agent is too old/) { host.delete_image("noble.img") }
    methods.should eq(["features"])
  end
end
