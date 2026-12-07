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
    rules = document.xpath_nodes("/filter/rule").reject { |node| node.children.select(&.element?).first.name == "icmpv6" }
    rules.map { |node| {node["action"], node["direction"], node.children.select(&.element?).first.name} }.should eq([
      {"accept", "out", "all"},
      {"accept", "in", "all"},
      {"accept", "in", "udp"},
      {"accept", "out", "all-ipv6"},
      {"accept", "in", "all-ipv6"},
      {"accept", "in", "udp-ipv6"},
      {"drop", "in", "all"},
      {"drop", "in", "all-ipv6"},
    ])
    rules[1].xpath_node("all").not_nil!["state"].should eq("ESTABLISHED,RELATED")
    rules[2].xpath_node("udp").not_nil!["dstportstart"].should eq("41641")
    rules[5].xpath_node("udp-ipv6").not_nil!["dstportstart"].should eq("41641")
    document.xpath_node("/filter/filterref").not_nil!["filter"].should eq("clean-traffic")
  end

  it "lets neighbor discovery through both ways without connection tracking" do
    document = XML.parse(Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [] of Hotdish::HostTypes::FirewallRule))
    ndp = document.xpath_nodes("/filter/rule").select { |node| node.children.select(&.element?).first.name == "icmpv6" }
    ndp.map { |node| {node["direction"], node["statematch"], node.xpath_node("icmpv6").not_nil!["type"]} }.should eq(
      {"out", "in"}.to_a.flat_map { |direction| %w(1 2 3 4 135 136).map { |type| {direction, "false", type} } }
    )
  end

  it "applies anywhere rules to both families and address rules only to their own" do
    document = XML.parse(Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 22), rule("tcp", 443, source: "2001:db8::/32"), rule("udp", 53, source: "203.0.113.0/24"), rule("icmp")]))
    allowed = document.xpath_nodes("/filter/rule[@priority='200']").map do |node|
      child = node.children.select(&.element?).first
      {child.name, child["srcipaddr"]?, child["dstportstart"]?}
    end
    allowed.should eq([
      {"tcp", nil, "22"},
      {"tcp-ipv6", nil, "22"},
      {"tcp-ipv6", "2001:db8::", "443"},
      {"udp", "203.0.113.0", "53"},
      {"icmp", nil, nil},
      {"icmpv6", nil, nil},
    ])
  end

  it "accepts IPv6 sources and treats ::/0 as anywhere" do
    Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "2001:db8::/32"), rule("tcp", 22, source: "2001:db8::1")])
    xml = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 22, source: "::/0")])
    XML.parse(xml).xpath_node("/filter/rule/tcp-ipv6").not_nil!["srcipaddr"]?.should be_nil
    expect_raises(Hotdish::Host::Error, /source/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "2001:db8::/32' foo='")]) }
  end

  it "picks the base filter from the address families" do
    Hotdish::LocalHost::Nwfilter.base_for(["10.0.0.5"]).should eq("clean-traffic")
    Hotdish::LocalHost::Nwfilter.base_for(["10.0.0.5", "2001:db8::5"]).should eq("hotdish-clean-traffic")
    Hotdish::LocalHost::Nwfilter.base_for(["2001:db8::5"]).should eq("hotdish-clean-traffic-v6")
  end

  it "locks IPv6 to the vm's addresses and stops router advertisements and redirects" do
    document = XML.parse(Hotdish::LocalHost::Nwfilter.guard_xml)
    filter = document.xpath_node("/filter").not_nil!
    filter["chain"].should eq("ipv6-hotdish")
    rules = document.xpath_nodes("/filter/rule").map do |node|
      child = node.children.find(&.element?)
      {node["action"], node["direction"], child.try(&.["srcipaddr"]?), child.try(&.["type"]?)}
    end
    rules.should eq([
      {"drop", "out", nil, "134"},
      {"drop", "out", nil, "137"},
      {"drop", "in", nil, "137"},
      {"return", "out", "::", nil},
      {"return", "out", "fe80::", nil},
      {"return", "out", "$IPV6", nil},
      {"drop", "out", nil, nil},
    ])
  end

  it "builds the dual stack base like clean-traffic plus the IPv6 guard" do
    refs = XML.parse(Hotdish::LocalHost::Nwfilter.base_xml("hotdish-clean-traffic")).xpath_nodes("/filter/filterref").map(&.["filter"])
    refs.should eq(["no-mac-spoofing", "no-ip-spoofing", "allow-incoming-ipv4", "no-arp-spoofing", "hotdish-no-ipv6-spoofing", "allow-incoming-ipv6", "no-other-l2-traffic", "qemu-announce-self"])
    v6 = XML.parse(Hotdish::LocalHost::Nwfilter.base_xml("hotdish-clean-traffic-v6"))
    v6.xpath_nodes("/filter/filterref").map(&.["filter"]).should eq(["no-mac-spoofing", "hotdish-no-ipv6-spoofing", "allow-incoming-ipv6", "no-other-l2-traffic", "qemu-announce-self"])
    v6.xpath_nodes("/filter/rule/mac").map(&.["protocolid"]).should eq(["ipv6"])
  end

  it "re-renders an older firewall on a new base and keeps its rules" do
    old = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", starter_rules, "acab6bd9-19f1-4802-a338-7fd8a589c786")
    Hotdish::LocalHost::Nwfilter.rules_of(old).map(&.protocol).should eq(starter_rules.map(&.protocol))
    rebased = Hotdish::LocalHost::Nwfilter.rebase(old, "hotdish-clean-traffic")
    Hotdish::LocalHost::Nwfilter.base_of(rebased).should eq("hotdish-clean-traffic")
    Hotdish::LocalHost::Nwfilter.uuid(rebased).should eq("acab6bd9-19f1-4802-a338-7fd8a589c786")
    Hotdish::LocalHost::Nwfilter.rules_of(rebased).should eq(Hotdish::LocalHost::Nwfilter.rules_of(old))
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
    expect_raises(Hotdish::Host::Error, /source/) { Hotdish::LocalHost::Nwfilter.validate!([rule("tcp", 22, source: "fd00::/129")]) }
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

  it "refuses to pretend when VM firewalls are off and says where to turn them on" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "0")
    with_filter(harness, "clean-traffic")
    expect_raises(Hotdish::Host::Error, /VM firewalls are off on local. Turn them on under Hosts, local, Security first/) do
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

  it "defines the IPv6 filters and points a dual stack vm at them" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    with_filter(harness, "clean-traffic")
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"])
    defined = harness.runner.calls.select { |call| call.args.includes?("nwfilter-define") }.map { |call| XML.parse(call.input.not_nil!).xpath_node("/filter").not_nil!["name"] }
    defined.should eq(["hotdish-no-ipv6-spoofing", "hotdish-clean-traffic"])
    device = XML.parse(harness.runner.find("virsh", host_args("update-device")).not_nil!.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("hotdish-clean-traffic")
    device.xpath_nodes("/interface/filterref/parameter").map { |node| {node["name"], node["value"]} }.should eq([{"IP", "10.77.0.10"}, {"IPV6", "2001:db8::10"}])
  end

  it "uses the IPv6-only base for a vm without IPv4" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    with_filter(harness, "clean-traffic")
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["2001:db8::10"])
    device = XML.parse(harness.runner.find("virsh", host_args("update-device")).not_nil!.input.not_nil!)
    device.xpath_node("/interface/filterref").not_nil!["filter"].should eq("hotdish-clean-traffic-v6")
  end

  it "refuses an IPv6 firewall while IPv6 bridge filtering is off" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "1")
    path = File.join(harness.root, "bridge-nf-call-ip6tables")
    File.write(path, "0\n")
    harness.host.bridge_filter6_switch = path
    with_filter(harness, "hotdish-clean-traffic", ["10.77.0.10", "2001:db8::10"])
    expect_raises(Hotdish::Host::Error, /IPv6 bridge filtering is off/) do
      harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"], [rule("tcp", 22)])
    end
  end

  it "renders the firewall on the IPv6 base when the vm has IPv6" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "1")
    path = File.join(harness.root, "bridge-nf-call-ip6tables")
    File.write(path, "1\n")
    harness.host.bridge_filter6_switch = path
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stderr: "error: Network filter not found: no nwfilter with matching name", exit_code: 1)
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["2001:db8::10"], [rule("tcp", 22)])
    define = harness.runner.calls.select { |call| call.args.includes?("nwfilter-define") }.last
    XML.parse(define.input.not_nil!).xpath_node("/filter/filterref").not_nil!["filter"].should eq("hotdish-clean-traffic-v6")
  end

  it "re-renders the firewall when a vm gains IPv6" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    bridge_switch(harness, "1")
    path = File.join(harness.root, "bridge-nf-call-ip6tables")
    File.write(path, "1\n")
    harness.host.bridge_filter6_switch = path
    old = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 22)], "acab6bd9-19f1-4802-a338-7fd8a589c786").gsub(/<rule[^>]*>\s*<(all|udp|icmpv6)-ipv6[^>]*\/>\s*<\/rule>/, "")
    harness.runner.on("virsh", host_args("nwfilter-dumpxml", "hotdish-fw-web01"), stdout: old)
    with_filter(harness, "hotdish-fw-web01")
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"])
    define = harness.runner.calls.select { |call| call.args.includes?("nwfilter-define") }.last
    filter = XML.parse(define.input.not_nil!)
    filter.xpath_node("/filter").not_nil!["name"].should eq("hotdish-fw-web01")
    filter.xpath_node("/filter/filterref").not_nil!["filter"].should eq("hotdish-clean-traffic")
    filter.xpath_node("/filter/rule/tcp-ipv6").not_nil!["dstportstart"].should eq("22")
  end

  it "switches VM firewalls through the helper and reports the state it ends in" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", stdout: "on\n")
    harness.host.set_vm_firewalls(true).should eq("on")
    harness.runner.calls.find(&.args.includes?("vm-firewalls")).not_nil!.args.last(2).should eq(["vm-firewalls", "on"])
  end

  it "passes on why the helper won't turn VM firewalls on" do
    harness = SpecSupport::Harness.new
    harness.runner.on("sudo", stderr: "hotdish-helper: VM firewalls can't be turned on here because docker is installed\n", exit_code: 1)
    expect_raises(Hotdish::Host::Error, "VM firewalls can't be turned on here because docker is installed") do
      harness.host.set_vm_firewalls(true)
    end
  end

  it "asks the helper to route IPv6 only for routed addresses" do
    harness = SpecSupport::Harness.new
    harness.host.prepare_ipv6("br0", [] of String)
    harness.runner.calls.any?(&.args.includes?("ipv6-routed")).should be_false
    harness.host.prepare_ipv6("br0", ["2001:db8::100"])
    harness.runner.calls.find(&.args.includes?("ipv6-routed")).not_nil!.args.last(3).should eq(["ipv6-routed", "br0", "2001:db8::100"])
    expect_raises(Hotdish::Host::Error, /isn't a valid IPv6 address/) { harness.host.prepare_ipv6("br0", ["10.0.0.1"]) }
  end

  it "is skipped with the traffic filter" do
    harness = SpecSupport::Harness.new
    harness.host.skip_ip_filter = true
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [rule("tcp", 22)])
    harness.runner.ran?("virsh", host_args("nwfilter-define")).should be_false
  end
end

private def ipv6_ready(harness : SpecSupport::Harness) : Nil
  bridge_switch(harness, "1")
  path = File.join(harness.root, "bridge-nf-call-ip6tables")
  File.write(path, "1\n")
  harness.host.bridge_filter6_switch = path
  harness.host.forward6_dir = File.join(harness.root, "vm6")
  Dir.mkdir_p(harness.host.forward6_dir)
end

private def forward6_calls(harness : SpecSupport::Harness) : Array(Array(String))
  harness.runner.calls.select(&.args.includes?("vm6-firewall")).map { |call| call.args[call.args.index!("vm6-firewall")..] }
end

describe "the IPv6 forward firewall" do
  it "turns firewall rules into helper rules for IPv6 only" do
    rules = [
      rule("tcp", 443),
      rule("tcp", 8000, 8100, "2001:db8:9::/64"),
      rule("tcp", 22, nil, "203.0.113.0/24"),
      rule("udp", 53, 53),
      rule("icmp"),
      rule("any", source: "100.64.0.0/10"),
      rule("any", source: "::/0"),
    ]
    Hotdish::LocalHost::Nwfilter.forward_rules(rules).should eq([
      "tcp,443,,any",
      "tcp,8000,8100,2001:db8:9::/64",
      "udp,53,,any",
      "icmp,,,any",
      "any,,,any",
    ])
  end

  it "asks the helper to filter forwarded IPv6 to the vm with its firewall" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    ipv6_ready(harness)
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stderr: "error: Network filter not found: no nwfilter with matching name", exit_code: 1)
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"], [rule("tcp", 443), rule("tcp", 22, nil, "203.0.113.0/24")])
    forward6_calls(harness).should eq([["vm6-firewall", "set", "web01", "2001:db8::10", "tcp,443,,any"]])
  end

  it "leaves the helper alone for an IPv4-only vm" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    ipv6_ready(harness)
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stderr: "error: Network filter not found: no nwfilter with matching name", exit_code: 1)
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10"], [rule("tcp", 443)])
    forward6_calls(harness).should be_empty
  end

  it "clears the forward rules when the firewall is turned off or the vm is removed" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    ipv6_ready(harness)
    with_filter(harness, "hotdish-fw-web01", ["10.77.0.10", "2001:db8::10"])
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"], nil)
    forward6_calls(harness).should be_empty
    File.write(File.join(harness.host.forward6_dir, "web01.nft"), "table ip6 hdvm6_web01 {}\n")
    harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::10"], nil)
    forward6_calls(harness).should eq([["vm6-firewall", "clear", "web01"]])
  end

  it "says why when the helper refuses" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    ipv6_ready(harness)
    harness.runner.on("virsh", host_args("nwfilter-dumpxml"), stderr: "error: Network filter not found: no nwfilter with matching name", exit_code: 1)
    harness.runner.on("sudo", stderr: "hotdish-helper: nft rejected the ipv6 firewall rules for web01: syntax error\n", exit_code: 1)
    expect_raises(Hotdish::Host::Error, /nft rejected the ipv6 firewall rules/) do
      harness.host.set_firewall("web01", "52:54:00:aa:bb:10", ["2001:db8::10"], [rule("tcp", 443)])
    end
  end

  it "moves the forward rules to the new address when an address change keeps the firewall" do
    harness = SpecSupport::Harness.new(domain_state: "running")
    ipv6_ready(harness)
    existing = Hotdish::LocalHost::Nwfilter.render("hotdish-fw-web01", [rule("tcp", 443)], "acab6bd9-19f1-4802-a338-7fd8a589c786", "hotdish-clean-traffic")
    harness.runner.on("virsh", host_args("nwfilter-dumpxml", "hotdish-fw-web01"), stdout: existing)
    with_filter(harness, "hotdish-fw-web01", ["10.77.0.10", "2001:db8::10"])
    harness.host.set_ip_filter("web01", "52:54:00:aa:bb:10", ["10.77.0.10", "2001:db8::20"])
    forward6_calls(harness).last.should eq(["vm6-firewall", "set", "web01", "2001:db8::20", "tcp,443,,any"])
  end
end
