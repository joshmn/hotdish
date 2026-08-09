require "xml"
require "./support/harness"
require "../../src/hotdish/local_host/move"

private def placed_xml(source : String, vcpus : Int32 = 4) : XML::Node
  harness = SpecSupport::Harness.new
  name = "web01"
  Dir.mkdir_p(Hotdish::Paths.disks)
  staged = Hotdish::Paths.disk(name) + Hotdish::LocalHost::MOVE_STAGED
  File.write(staged, "qcow2 bytes")
  harness.runner.handle do |command, args, _|
    next unless command == "qemu-img" && args[0] == "info"
    SpecSupport::ScriptedRunner.result(%({"format": "qcow2", "virtual-size": 21474836480}))
  end
  request = Hotdish::HostTypes::MovePlace.new(
    vm_name: name, xml: source, network: SpecSupport::Builders.spec.network, netplan: "network: {}\n",
    vcpus: vcpus, ram_mb: 4096_i64, uuid: nil, bytes: File.size(staged).to_i64, virtual_bytes: 21474836480_i64
  )
  harness.host.move_place(request)
  define = harness.runner.find("virsh", "-c", "qemu:///system", "define").not_nil!
  XML.parse(define.input.not_nil!)
end

private def tuned : String
  SpecSupport.fixture("backups/domain_tuned.xml")
end

describe "moving a VM keeps how it was set up" do
  it "carries discard, rng, CPU weight, speed limits, the watchdog and crash restart to the new server" do
    xml = placed_xml(tuned, vcpus: 3)
    driver = xml.xpath_node("/domain/devices/disk/driver").not_nil!
    driver["discard"].should eq("unmap")
    driver["detect_zeroes"].should eq("unmap")
    xml.xpath_node("/domain/devices/rng/backend").not_nil!.content.should eq("/dev/urandom")
    xml.xpath_node("/domain/cputune/shares").not_nil!.content.should eq("300")
    xml.xpath_node("/domain/devices/disk/iotune/read_bytes_sec").should_not be_nil
    xml.xpath_node("/domain/devices/interface/bandwidth/outbound").should_not be_nil
    xml.xpath_node("/domain/devices/watchdog").not_nil!["action"].should eq("reset")
    xml.xpath_node("/domain/devices/panic").not_nil!["model"].should eq("isa")
    xml.xpath_node("/domain/on_crash").not_nil!.content.should eq("restart")
  end

  it "doesn't add any of it to a VM that never had it" do
    plain = tuned.gsub(" discard='unmap' detect_zeroes='unmap'", "")
      .sub(/<cputune>.*?<\/cputune>/m, "").sub(/<iotune>.*?<\/iotune>/m, "").sub(/<bandwidth>.*?<\/bandwidth>/m, "")
      .sub(/<watchdog.*?<\/watchdog>/m, "").sub(/<panic.*?<\/panic>/m, "")
    xml = placed_xml(plain)
    xml.xpath_node("/domain/devices/disk/driver").not_nil!["discard"]?.should be_nil
    xml.xpath_node("//cputune").should be_nil
    xml.xpath_node("//iotune").should be_nil
    xml.xpath_node("//bandwidth").should be_nil
    xml.xpath_node("//watchdog").should be_nil
    xml.xpath_node("//panic").should be_nil
  end
end
