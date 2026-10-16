require "../spec_helper"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

describe "Hotdish::FakeHost images" do
  it "starts with the default image, downloads others and deletes them" do
    host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
    host.arch = "amd64"
    host.list_images.map(&.file).should eq(["noble-server-cloudimg-amd64.img"])
    image = SpecSupport::Builders.image("amd64").copy_with(path: "/var/lib/hotdish/host/images/debian-12-genericcloud-amd64.qcow2", source_url: "https://cloud.debian.org/debian-12-genericcloud-amd64.qcow2")
    reporter = Hotdish::Jobs::MemoryReporter.new
    host.fetch_image(image, reporter).file.should eq("debian-12-genericcloud-amd64.qcow2")
    host.list_images.map(&.file).should contain("debian-12-genericcloud-amd64.qcow2")
    host.delete_image("debian-12-genericcloud-amd64.qcow2")
    host.list_images.map(&.file).should_not contain("debian-12-genericcloud-amd64.qcow2")
    expect_raises(Hotdish::Host::NotFound) { host.delete_image("gone.img") }
  end
end
