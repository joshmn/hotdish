require "../spec_helper"

module HelperBridgeCheckSpec
  HELPER = File.expand_path("../../deploy/hotdish-helper", __DIR__)

  def self.function(text : String, name : String) : String
    text.match(/^#{Regex.escape(name)}\(\) \{\n.*?^\}\n/m).not_nil![0]
  end

  def self.check(ip6 : String) : String
    text = File.read(HELPER)
    dir = SpecSupport.tmpdir
    conf = File.join(dir, "91-hotdish-vm-firewall.conf")
    File.write(conf, "net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\n")
    bin = File.join(dir, "bin")
    Dir.mkdir_p(bin)
    values = {"net.bridge.bridge-nf-call-iptables" => "1", "net.bridge.bridge-nf-call-ip6tables" => ip6, "net.bridge.bridge-nf-call-arptables" => "0"}
    cases = values.map { |key, value| "  #{key}) echo #{value} ;;\n" }.join
    File.write(File.join(bin, "sysctl"), "#!/bin/sh\ncase \"$2\" in\n#{cases}esac\n", perm: 0o755)
    script = String.build do |io|
      io << "VM_FIREWALL_SYSCTL=" << Process.quote_posix(conf) << "\n"
      io << "item() { echo \"$1|$3|$4|$5\"; }\n"
      io << "forward_drops() { return 1; }\n"
      io << function(text, "sysctl_value") << function(text, "vm_firewall_ipv6") << function(text, "check_bridge_filtering")
      io << "check_bridge_filtering\n"
    end
    runner = File.join(dir, "run.sh")
    File.write(runner, script)
    output = IO::Memory.new
    Process.run("bash", [runner], output: output, env: {"PATH" => "#{bin}:#{ENV["PATH"]}"}).success?.should be_true
    output.to_s.strip
  end
end

describe "hotdish-helper bridge filtering check" do
  it "says ipv6 vm firewalls work when the switch is really on" do
    HelperBridgeCheckSpec.check("1").should start_with("bridge_nf|true|")
  end

  it "fails when ipv6 vm firewalls are set up but the running switch is off" do
    line = HelperBridgeCheckSpec.check("0")
    line.should start_with("bridge_nf|false|net.bridge.bridge-nf-call-ip6tables is 0")
    line.should end_with("|manual")
  end
end
