require "../spec_helper"

module InstallSysctlSpec
  SCRIPT = File.expand_path("../../deploy/install.sh", __DIR__)

  def self.content(vm_firewall : String?) : String
    function = File.read(SCRIPT).match(/^hotdish_sysctl\(\) \{\n.*?^\}\n/m).not_nil![0]
    dir = SpecSupport.tmpdir
    path = File.join(dir, "91-hotdish-vm-firewall.conf")
    File.write(path, vm_firewall) if vm_firewall
    runner = File.join(dir, "run.sh")
    File.write(runner, "VM_FIREWALL_SYSCTL=#{Process.quote_posix(path)}\n#{function}hotdish_sysctl 1 1 1\n")
    output = IO::Memory.new
    status = Process.run("bash", [runner], output: output)
    status.success?.should be_true
    output.to_s
  end
end

describe "install.sh sysctl file" do
  it "leaves ip6tables bridge filtering alone once the vm firewall step turned it on" do
    text = InstallSysctlSpec.content("net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\n")
    text.should_not contain("bridge-nf-call-ip6tables")
    text.should contain("net.bridge.bridge-nf-call-iptables = 1\n")
    text.should contain("net.bridge.bridge-nf-call-arptables = 0\n")
  end

  it "turns ip6tables bridge filtering off when ipv6 vm firewalls aren't on" do
    InstallSysctlSpec.content("net.bridge.bridge-nf-call-iptables = 1\n").should contain("net.bridge.bridge-nf-call-ip6tables = 0\n")
    InstallSysctlSpec.content(nil).should contain("net.bridge.bridge-nf-call-ip6tables = 0\n")
  end
end

describe "install.sh hardening" do
  it "only loads br_netfilter when vm firewalls were turned on" do
    text = File.read(InstallSysctlSpec::SCRIPT)
    function = text.match(/^harden_sysctl_and_logs\(\) \{\n.*?^\}\n/m).not_nil![0]
    head = function.split("local sysctl_content").first
    head.should contain("local bridge_nf=0")
    head.index("modprobe br_netfilter").not_nil!.should be > head.index(%(if [ -e "$VM_FIREWALL_SYSCTL" ])).not_nil!
  end
end

