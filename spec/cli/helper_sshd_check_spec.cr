require "../spec_helper"

describe "hotdish-helper sshd calls" do
  helper = File.read(File.expand_path("../../deploy/hotdish-helper", __DIR__))

  it "creates /run/sshd before asking sshd, since ubuntu only makes it while ssh.service runs" do
    function = helper.match(/^sshd_check\(\) \{\n.*?^\}\n/m).not_nil![0]
    function.should contain("install -d -m 0755 /run/sshd")
  end

  it "never calls sshd -T or -t directly" do
    helper.scan(/(?<![_\w])sshd -[tT]\b/).size.should eq(0)
  end
end
