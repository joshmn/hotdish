require "../spec_helper"
require "./support/harness"

private def disk_file(path : String) : String
  Dir.mkdir_p(File.dirname(path))
  File.write(path, "disk")
  path
end

describe "disk use on a local host" do
  it "reads each vm's filesystems from its guest agent" do
    harness = SpecSupport::Harness.new
    harness.agent.fsinfo = SpecSupport.fixture("local_host/guest_fsinfo.json").gsub("\n", "")
    filesystems = harness.host.guest_filesystems("web-01").not_nil!
    filesystems.map(&.mount).should eq(["/", "/boot/efi", "/srv/data"])
    harness.agent.commands.should contain("guest-get-fsinfo")
  end

  it "returns nothing when the guest agent can't report filesystems" do
    harness = SpecSupport::Harness.new
    harness.host.guest_filesystems("web-01").should be_nil
  end

  it "adds up what each vm's disks, data disks and snapshot files take on the host" do
    harness = SpecSupport::Harness.new
    root = disk_file(Hotdish::Paths.disk("web-01"))
    overlay = disk_file("#{root}.daily-1")
    data = disk_file(Hotdish::Paths.data_disk("web-01", "data"))
    other = disk_file(Hotdish::Paths.disk("web-012"))
    disk_file(File.join(Hotdish::Paths.disks, "stray.qcow2"))
    harness.runner.on("virsh", "-c", "qemu:///system", "list", "--all", "--name", stdout: "web-01\nweb-012\nno-files\n\n")
    harness.runner.handle do |command, args, _|
      next unless command == "du"
      sizes = {root => 9_i64 << 30, overlay => 1_i64 << 30, data => 2_i64 << 30, other => 512_i64 << 20}
      SpecSupport::ScriptedRunner.result(args.compact_map { |path| sizes[path]?.try { |bytes| "#{bytes}\t#{path}" } }.join("\n"))
    end
    usage = harness.host.vm_disk_usage.to_h { |entry| {entry.name, entry.host_bytes} }
    usage.should eq({"web-01" => 12_i64 << 30, "web-012" => 512_i64 << 20})
    harness.runner.find("du").not_nil!.args.should_not contain(File.join(Hotdish::Paths.disks, "stray.qcow2"))
  end
end
