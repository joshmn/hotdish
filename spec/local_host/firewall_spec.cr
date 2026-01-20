require "../spec_helper"
require "./support/harness"

private def host_args(*rest : String) : Array(String)
  ["-c", "qemu:///system"] + rest.to_a
end

private def rule(protocol : String, from : Int32? = nil, to : Int32? = nil, source : String = "any") : Hotdish::HostTypes::FirewallRule
  Hotdish::HostTypes::FirewallRule.new(protocol, from, to, source)
end

private def starter_rules : Array(Hotdish::HostTypes::FirewallRule)
  [
    rule("tcp", 80),
    rule("tcp", 443),
    rule("tcp", 8000, 8100, "203.0.113.0/24"),
    rule("udp", 51820, nil, "198.51.100.7"),
    rule("icmp"),
    rule("any", source: "100.64.0.0/10"),
  ]
end

private def with_filter(harness : SpecSupport::Harness, filter : String, ips : Array(String) = ["10.77.0.10"]) : Nil
  xml = SpecSupport.fixture("local_host/dumpxml_bridge_shutoff.xml").gsub("52:54:00:aa:bb:04", "52:54:00:aa:bb:10")
  params = ips.map { |ip| "<parameter name='IP' value='#{ip}'/>" }.join
  xml = xml.sub("<model type='virtio'/>\n      <address type='pci' domain='0x0000' bus='0x01'", "<model type='virtio'/><filterref filter='#{filter}'>#{params}</filterref>\n      <address type='pci' domain='0x0000' bus='0x01'")
  harness.runner.on("virsh", host_args("dumpxml"), stdout: xml)
end

private def bridge_switch(harness : SpecSupport::Harness, value : String) : Nil
  path = File.join(harness.root, "bridge-nf-call-iptables")
  File.write(path, "#{value}\n")
  harness.host.bridge_filter_switch = path
end

describe Hotdish::LocalHost::Nwfilter do
  it "renders the per-vm filter on top of clean-traffic" do
    xml = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", starter_rules)
    xml.strip.should eq(SpecSupport.fixture("local_host/nwfilter_web01.xml").strip)
  end

  it "keeps the uuid of an existing filter so libvirt accepts the redefine" do
    xml = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [] of Hotdish::HostTypes::FirewallRule, "acab6bd9-19f1-4802-a338-7fd8a589c786")
    XML.parse(xml).xpath_node("/filter/uuid").not_nil!.content.should eq("acab6bd9-19f1-4802-a338-7fd8a589c786")
    Hotdish::LocalHost::Nwfilter.uuid(xml).should eq("acab6bd9-19f1-4802-a338-7fd8a589c786")
  end

  it "denies everything inbound with no rules but keeps outbound, replies and tailscale" do
    document = XML.parse(Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [] of Hotdish::HostTypes::FirewallRule))
    rules = document.xpath_nodes("/filter/rule")
    rules.map { |node| {node["action"], node["direction"], node.children.select(&.element?).first.name} }.should eq([
      {"accept", "out", "all"},
      {"accept", "in", "all"},
      {"accept", "in", "udp"},
      {"drop", "in", "all"},
    ])
    rules[1].xpath_node("all").not_nil!["state"].should eq("ESTABLISHED,RELATED")
    rules[2].xpath_node("udp").not_nil!["dstportstart"].should eq("41641")
    document.xpath_node("/filter/filterref").not_nil!["filter"].should eq("clean-traffic")
  end

  it "drops duplicate rules from overlapping policies" do
    xml = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 22), rule("tcp", 22)])
    XML.parse(xml).xpath_nodes("/filter/rule/tcp").size.should eq(1)
  end

  it "treats 0.0.0.0/0 as anywhere" do
    xml = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 22, source: "0.0.0.0/0")])
    XML.parse(xml).xpath_node("/filter/rule/tcp").not_nil!["srcipaddr"]?.should be_nil
  end

  it "rejects rules it can't express" do
    expect_raises(Hotdish::Host::Error, /protocol/) { Hotdish::LocalHost::Nwfilter.validate!([rule("sctp", 1)]) }
    expect_raises(Hotdish::Host::Error, /isn't between 1 and 65535/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 0)]) }
    expect_raises(Hotdish::Host::Error, /isn't between 1 and 65535/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 1, 70000)]) }
    expect_raises(Hotdish::Host::Error, /ends before it starts/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 90, 80)]) }
    expect_raises(Hotdish::Host::Error, /can't have ports/) { Hotdish::LocalHost::Nwfilter.validate!([rule("icmp", 1)]) }
    expect_raises(Hotdish::Host::Error, /source/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "10.0.0.0/33")]) }
    expect_raises(Hotdish::Host::Error, /source/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "fd00::/8")]) }
    expect_raises(Hotdish::Host::Error, /source/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "10.0.0.1' foo='")]) }
  end

  it "only names filters after valid vm names" do
    Hotdish::LocalHost::Nwfilter.name_for("web01").should eq("hotdish-fw-web01")
    expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Nwfilter.name_for("../etc") }
  end
end

describe "Hotdish::LocalHost#set_firewall" do
  it "defines the filter and points the running interface at it" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "1")
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stderr: "error: Network filter not found: no nwfilter with matching name 'hotdish-fw-web01'", exit_code: 1)
    with_filter(harness, "clean-traffic", ["10.77.0.10", "10.77.0.11"])
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], starter_rules)
    define = harness.runner.find("virsh", host_args("nwfilter-define")).not_nil!
    define.args.should eq(host_args("nwfilter-define", "/dev/stdin"))
    XML.parse(define.input.not_nil!).xpath_node("/filter").not_nil!["name"].should eq("hotdish-fw-web01")
    XML.parse(define.input.not_nil!).xpath_node("/filter/uuid").should be_nil
    update = harness.runner.find("virsh", host_args("update-device")).not_nil!
    update.args.should eq(host_args("update-device", "web01", "/dev/stdin", "--config", "--live"))
    device = XML.parse(update.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("hotdish-fw-web01")
    device.xpath_nodes("/interface/filterref/parameter").map(&.["value"]).should eq(["10.77.0.10", "10.77.0.11"])
  end

  it "only redefines the filter when the interface already uses it" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "1")
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stdout: "<filter name='hotdish-fw-web01' chain='root'><uuid>acab6bd9-19f1-4802-a338-7fd8a589c786</uuid></filter>")
    with_filter(harness, "hotdish-fw-web01")
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [rule("tcp", 22)])
    define = harness.runner.find("virsh", host_args("nwfilter-define")).not_nil!
    XML.parse(define.input.not_nil!).xpath_node("/filter/uuid").not_nil!.content.should eq("acab6bd9-19f1-4802-a338-7fd8a589c786")
    harness.runner.ran?("virsh", host_args("update-device")).should be_false
  end

  it "uses the given addresses when the interface has no filter yet" do
    harness = SpecSupport::Harness.new(domain_state: "shut off")
    bridge_switch(harness, "1")
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [] of Hotdish::HostTypes::FirewallRule)
    update = harness.runner.find("virsh", host_args("update-device")).not_nil!
    update.args.should eq(host_args("update-device", "web01", "/dev/stdin", "--config"))
    XML.parse(update.input.not_nil!).xpath_node("/interface/filterref/parameter").not_nil!["value"].should eq("10.77.0.10")
  end

  it "refuses to pretend when bridge filtering is off" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "0")
    with_filter(harness, "clean-traffic")
    expect_raises(Hotdish::Host::Error, /bridge filtering is off/) do
      harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [rule("tcp", 22)])
    end
    harness.runner.ran?("virsh", host_args("nwfilter-define")).should be_false
    harness.runner.ran?("virsh", host_args("update-device")).should be_false
  end

  it "goes back to clean-traffic and removes the filter when turned off" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "0")
    with_filter(harness, "hotdish-fw-web01", ["10.77.0.10"])
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.99"], nil)
    update = harness.runner.find("virsh", host_args("update-device")).not_nil!
    device = XML.parse(update.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
    device.xpath_node("/interface/filterref/parameter").not_nil!["value"].should eq("10.77.0.10")
    harness.runner.ran?("virsh", host_args("nwfilter-undefine", "hotdish-fw-web01")).should be_true
    harness.runner.ran?("virsh", host_args("nwfilter-define")).should be_false
  end

  it "turning off a vm that never had a firewall leaves the interface alone" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    with_filter(harness, "clean-traffic")
    harness.runner.on("virsh", host_args("nwfilter-undefine"), stderr: "error: Network filter not found: no nwfilter with matching name 'hotdish-fw-web01'", exit_code: 1)
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], nil)
    harness.runner.ran?("virsh", host_args("update-device")).should be_false
  end

  it "fails for an unknown mac" do
    harness = SpecSupport::Harness.new
    bridge_switch(harness, "1")
    expect_raises(Hotdish::Host::Error, /no network interface/) { harness.host.set_firewall("web01", "52:54:00:ff:ff:ff", ["10.0.0.1"], [rule("tcp", 22)]) }
  end

  it "keeps the firewall when an address change updates the filter" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    with_filter(harness, "hotdish-fw-web01")
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.20"])
    device = XML.parse(harness.runner.find("virsh", host_args("update-device")).not_nil!.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("hotdish-fw-web01")
    device.xpath_node("/interface/filterref/parameter").not_nil!["value"].should eq("10.77.0.20")
  end

  it "doesn't adopt another vm's firewall on an address change" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    with_filter(harness, "hotdish-fw-other")
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.20"])
    device = XML.parse(harness.runner.find("virsh", host_args("update-device")).not_nil!.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
  end

  it "removes the vm's filter with the domain" do
    harness = SpecSupport::Harness.new
    harness.host.remove_domain("web01")
    harness.runner.ran?("virsh", host_args("nwfilter-undefine", "hotdish-fw-web01")).should be_true
  end

  it "puts the firewall on during provisioning, before the guest finishes booting" do
    harness = SpecSupport::Harness.new
    bridge_switch(harness, "1")
    harness.host.provision(SpecSupport::Builders.spec.copy_with(firewall_rules: [rule("tcp", 443)]), harness.reporter)
    harness.runner.ran?("virsh", host_args("nwfilter-define", "/dev/stdin")).should be_true
    update = harness.runner.find("virsh", host_args("update-device")).not_nil!
    XML.parse(update.input.not_nil!).xpath_node("/interface/filterref").not_nil!["filter"].should eq("hotdish-fw-web01")
    harness.reporter.lines.any?(&.includes?("applying the firewall")).should be_true
  end

  it "falls back to the basic filter during provisioning when the firewall can't go on" do
    harness = SpecSupport::Harness.new
    bridge_switch(harness, "0")
    harness.host.provision(SpecSupport::Builders.spec.copy_with(firewall_rules: [rule("tcp", 443)]), harness.reporter)
    update = harness.runner.find("virsh", host_args("update-device")).not_nil!
    XML.parse(update.input.not_nil!).xpath_node("/interface/filterref").not_nil!["filter"].should eq("clean-traffic")
    harness.reporter.lines.any?(&.includes?("couldn't apply the firewall")).should be_true
  end

  it "is skipped with the traffic filter" do
    harness = SpecSupport::Harness.new
    harness.host.skip_ip_filter = true
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [rule("tcp", 22)])
    harness.runner.ran?("virsh", host_args("nwfilter-define")).should be_false
  end
end
