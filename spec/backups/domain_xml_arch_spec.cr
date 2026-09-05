require "../spec_helper"
require "xml"
require "../../src/hotdish/backups/backup_xml"

private def lab_options : Hotdish::Backups::DomainXml::Options
  Hotdish::Backups::DomainXml::Options.new(
    name: "hdtest-restored", mac: "52:54:00:aa:bb:77", disk_path: "/var/tmp/hdfix/hdtest-restored.qcow2",
    console_log: "/var/tmp/hdfix/hdtest-restored.log", vcpus: 2, ram_mb: 512_i64,
    interface: Hotdish::Backups::DomainXml::Interface.new("network", "default"),
    nvram_path: "/var/tmp/hdfix/hdtest-restored_VARS.fd"
  )
end

private def rewritten(fixture : String) : String
  Hotdish::Backups::DomainXml.rewrite(fixture, lab_options)
end

private def arm64 : String
  SpecSupport.fixture("backups/domain_arm64_libvirt10.xml")
end

describe "restoring or moving a VM to an aarch64 server" do
  it "uses the arm serial port and keeps the USB controller its tablet and keyboard need" do
    xml = XML.parse(rewritten(arm64))
    target = xml.xpath_node("/domain/devices/serial/target").not_nil!
    target["type"].should eq("system-serial")
    target.xpath_node("model").not_nil!["name"].should eq("pl011")
    controller = xml.xpath_node("/domain/devices/controller").not_nil!
    controller["type"].should eq("usb")
    controller["index"].should eq("0")
    controller["model"].should eq("qemu-xhci")
    xml.xpath_nodes("/domain/devices/input").map { |input| {input["type"], input["bus"]} }.should eq([{"tablet", "usb"}, {"keyboard", "usb"}])
  end

  it "comes out the same when a restored VM is restored again" do
    once = rewritten(arm64)
    rewritten(once).should eq(once)
  end

  it "drops USB and PS/2 input devices when the VM has no USB controller" do
    source = arm64.sub(/<controller type='usb'.*?<\/controller>\n/m, "").sub("<input type='keyboard' bus='usb'>", "<input type='mouse' bus='ps2'>")
    xml = XML.parse(rewritten(source))
    xml.xpath_node("/domain/devices/controller").should be_nil
    xml.xpath_nodes("/domain/devices/input").should be_empty
  end

  it "fixes an x86 serial port left over from an older restore" do
    source = arm64.sub("<target type='system-serial' port='0'>", "<target type='isa-serial' port='0'>").sub("<model name='pl011'/>", "<model name='isa-serial'/>")
    target = XML.parse(rewritten(source)).xpath_node("/domain/devices/serial/target").not_nil!
    target["type"].should eq("system-serial")
    target.xpath_node("model").not_nil!["name"].should eq("pl011")
  end

  it "keeps the pvpanic device, the virt machine and the arm firmware" do
    xml = XML.parse(rewritten(arm64))
    xml.xpath_node("/domain/devices/panic").not_nil!["model"].should eq("pvpanic")
    xml.xpath_node("/domain/os/type").not_nil!["arch"].should eq("aarch64")
    xml.xpath_node("/domain/os/loader").not_nil!.content.should start_with("/usr/share/AAVMF/")
  end
end

describe "restoring or moving a VM to an x86_64 server" do
  it "writes exactly what it wrote before the aarch64 fix" do
    rewritten(SpecSupport.fixture("backups/domain_amd64_libvirt10.xml")).should eq(SpecSupport.fixture("backups/domain_amd64_rewritten.xml"))
  end

  it "keeps the ISA serial port and leaves the USB controller to libvirt" do
    xml = XML.parse(rewritten(SpecSupport.fixture("backups/domain_amd64_libvirt10.xml")))
    target = xml.xpath_node("/domain/devices/serial/target").not_nil!
    target["type"].should eq("isa-serial")
    target.xpath_node("model").not_nil!["name"].should eq("isa-serial")
    xml.xpath_node("/domain/devices/controller").should be_nil
    xml.xpath_nodes("/domain/devices/input").map { |input| {input["type"], input["bus"]} }.should eq([{"tablet", "usb"}, {"mouse", "ps2"}, {"keyboard", "ps2"}])
  end
end
