require "../spec_helper"

module HelperVmFirewallsSpec
  HELPER = File.expand_path("../../deploy/hotdish-helper", __DIR__)

  def self.function(text : String, name : String) : String
    text.match(/^#{Regex.escape(name)}\(\) \{\n.*?^\}\n/m).not_nil![0]
  end

  def self.run(body : String, functions : Array(String), opted_in : Bool, iptables : String = "0", filters : String = "", drops : Bool = false) : {String, String}
    text = File.read(HELPER)
    dir = SpecSupport.tmpdir
    conf = File.join(dir, "91-hotdish-vm-firewall.conf")
    sysctl_file = File.join(dir, "90-hotdish.conf")
    File.write(conf, "net.bridge.bridge-nf-call-iptables = 1\n") if opted_in
    File.write(sysctl_file, "net.ipv4.ip_forward = 0\nnet.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-arptables = 0\n")
    bin = File.join(dir, "bin")
    Dir.mkdir_p(bin)
    values = {"net.bridge.bridge-nf-call-iptables" => iptables, "net.bridge.bridge-nf-call-ip6tables" => "0", "net.bridge.bridge-nf-call-arptables" => "0"}
    cases = values.map { |key, value| "  #{key}) echo #{value} ;;\n" }.join
    File.write(File.join(bin, "sysctl"), "#!/bin/sh\ncase \"$2\" in\n#{cases}esac\n", perm: 0o755)
    File.write(File.join(bin, "sed"), "#!/bin/sh\nif [ \"$1\" = -i ] && [ \"$(uname)\" = Darwin ]; then shift; exec /usr/bin/sed -i '' \"$@\"; fi\nexec /usr/bin/sed \"$@\"\n", perm: 0o755)
    File.write(File.join(bin, "virsh"), "#!/bin/sh\nprintf ' UUID   Name\\n------------\\n#{filters}'\n", perm: 0o755)
    script = String.build do |io|
      io << "VM_FIREWALL_SYSCTL=" << Process.quote_posix(conf) << "\n"
      io << "SYSCTL_FILE=" << Process.quote_posix(sysctl_file) << "\n"
      io << "item() { echo \"$1|$3|$4|$5\"; }\n"
      io << (drops ? "forward_drops() { echo \"docker is installed\"; return 0; }\n" : "forward_drops() { return 1; }\n")
      functions.each { |name| io << function(text, name) }
      io << body << "\n"
    end
    runner = File.join(dir, "run.sh")
    File.write(runner, script)
    output = IO::Memory.new
    Process.run("bash", [runner], output: output, error: output, env: {"PATH" => "#{bin}:#{ENV["PATH"]}"}).success?.should be_true
    {output.to_s.strip, File.exists?(conf) ? File.read(sysctl_file) : "removed\n" + File.read(sysctl_file)}
  end
end

describe "hotdish-helper vm firewalls" do
  it "wants bridge filtering off until vm firewalls are turned on" do
    output, _ = HelperVmFirewallsSpec.run("bridge_wanted", ["vm_firewall_ipv6", "bridge_wanted"], opted_in: false)
    output.should contain("net.bridge.bridge-nf-call-iptables 0")
    output, _ = HelperVmFirewallsSpec.run("bridge_wanted", ["vm_firewall_ipv6", "bridge_wanted"], opted_in: true)
    output.should_not contain("net.bridge.bridge-nf-call-iptables")
  end

  it "wants bridge filtering off when something drops forwarded traffic, even if vm firewalls were turned on" do
    output, _ = HelperVmFirewallsSpec.run("bridge_wanted", ["vm_firewall_ipv6", "bridge_wanted"], opted_in: true, drops: true)
    output.should contain("net.bridge.bridge-nf-call-iptables 0")
  end

  it "counts vm firewalls being off as fine" do
    output, _ = HelperVmFirewallsSpec.run("check_bridge_filtering", ["sysctl_value", "vm_firewall_ipv6", "check_bridge_filtering"], opted_in: false, iptables: "0")
    output.should start_with("bridge_nf|true|VM firewalls are off on this host")
    output.should end_with("|info")
  end

  it "flags bridge filtering that's on without vm firewalls so harden turns it off" do
    output, _ = HelperVmFirewallsSpec.run("check_bridge_filtering", ["sysctl_value", "vm_firewall_ipv6", "check_bridge_filtering"], opted_in: false, iptables: "1")
    output.should start_with("bridge_nf|false|")
    output.should end_with("|harden")
  end

  it "turns vm firewalls off on update when no vm has firewall rules" do
    output, sysctl = HelperVmFirewallsSpec.run("step_007-vm-firewall-opt-in", ["vm_firewalls_off", "vm_firewalls_in_use", "step_007-vm-firewall-opt-in"], opted_in: true, filters: " 1a2b  clean-traffic\\n")
    output.should contain("turned VM firewalls off")
    sysctl.should start_with("removed\n")
    sysctl.should contain("net.bridge.bridge-nf-call-iptables = 0\n")
  end

  it "leaves vm firewalls on during update when a vm has firewall rules" do
    output, sysctl = HelperVmFirewallsSpec.run("step_007-vm-firewall-opt-in", ["vm_firewalls_off", "vm_firewalls_in_use", "step_007-vm-firewall-opt-in"], opted_in: true, filters: " 1a2b  clean-traffic\\n 3c4d  hotdish-fw-web-01\\n")
    output.should contain("left VM firewalls on")
    sysctl.should_not start_with("removed")
    sysctl.should contain("net.bridge.bridge-nf-call-iptables = 1\n")
  end

  it "runs the opt-in step on update" do
    File.read(HelperVmFirewallsSpec::HELPER).should match(/^CONVERGE_STEPS=\(\n(?:  [^\n]*\n)*  007-vm-firewall-opt-in\n(?:  [^\n]*\n)*\)/m)
  end

  it "doesn't force vm firewalls on during update any more" do
    output, sysctl = HelperVmFirewallsSpec.run("step_002-vm-firewall", ["step_002-vm-firewall"], opted_in: false)
    output.should be_empty
    sysctl.should start_with("removed\n")
  end
end
