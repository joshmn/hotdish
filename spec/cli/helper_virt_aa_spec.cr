require "../spec_helper"

module HelperVirtAaSpec
  HELPER = File.expand_path("../../deploy/hotdish-helper", __DIR__)

  def self.run(dir : String) : String
    text = File.read(HELPER)
    function = text.match(/^step_006-virt-aa-helper-disks\(\) \{\n.*?^\}\n/m).not_nil![0]
    script = String.build do |io|
      io << "DISKS_DIR=/var/lib/hotdish/host/disks\n"
      io << "VIRT_AA_PROFILE=" << Process.quote_posix(File.join(dir, "usr.lib.libvirt.virt-aa-helper")) << "\n"
      io << "VIRT_AA_LOCAL=" << Process.quote_posix(File.join(dir, "local", "usr.lib.libvirt.virt-aa-helper")) << "\n"
      io << text.match(/^VIRT_AA_RULE=[^\n]*\n/m).not_nil![0]
      io << function << "step_006-virt-aa-helper-disks\n"
    end
    runner = File.join(dir, "run.sh")
    File.write(runner, script)
    Process.run("bash", [runner], output: Process::Redirect::Close).success?.should be_true
    path = File.join(dir, "local", "usr.lib.libvirt.virt-aa-helper")
    File.exists?(path) ? File.read(path) : ""
  end
end

describe "hotdish-helper update step 006-virt-aa-helper-disks" do
  it "lets virt-aa-helper read snapshot overlays in the disks folder, once" do
    dir = SpecSupport.tmpdir
    File.write(File.join(dir, "usr.lib.libvirt.virt-aa-helper"), "profile virt-aa-helper {}\n")
    HelperVirtAaSpec.run(dir).should eq("  /var/lib/hotdish/host/disks/* r,\n")
    HelperVirtAaSpec.run(dir).should eq("  /var/lib/hotdish/host/disks/* r,\n")
  end

  it "does nothing on a server without libvirt's apparmor profile" do
    HelperVirtAaSpec.run(SpecSupport.tmpdir).should eq("")
  end

  it "is in the list of update steps" do
    File.read(HelperVirtAaSpec::HELPER).should match(/^CONVERGE_STEPS=\(\n(?:  [^\n]*\n)*  006-virt-aa-helper-disks\n(?:  [^\n]*\n)*\)/m)
  end
end
