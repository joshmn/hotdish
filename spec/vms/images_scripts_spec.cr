require "./support/all"

describe Hotdish::VMs::Scripts do
  it "seeds the built-in baseline" do
    baseline = Hotdish::VMs::Scripts.baseline
    baseline.name.should eq("Guest baseline")
    baseline.builtin?.should be_true
    body = baseline.body
    body.should start_with("#!/bin/bash")
    body.should contain("set -euo pipefail")
    body.should contain("DEBIAN_FRONTEND=noninteractive")
    body.should contain("ufw default deny incoming")
    body.should contain("ufw allow 80/tcp")
    body.should contain("ufw allow 443/tcp")
    body.should contain("ufw allow in on tailscale0 to any port 22")
    body.should contain("ufw --force enable")
    body.should contain("unattended-upgrades")
    body.should_not contain("fail2ban")
    Process.run("bash", ["-n", "-c", body]).success?.should be_true
  end

  it "creates, updates and deletes scripts, but never the baseline" do
    actor = VMSpec.actor
    script = Hotdish::VMs::Scripts.create("rails", "echo hi\r\n", actor)
    script.body.should eq("echo hi\n")
    Hotdish::VMs::Scripts.update(script.id, "rails2", "echo bye", actor).name.should eq("rails2")
    expect_raises(Hotdish::VMs::ValidationError, /already exists/) { Hotdish::VMs::Scripts.create("rails2", "x", actor) }
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Scripts.create(" ", "x", actor) }
    expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Scripts.create("empty", " \n", actor) }
    Hotdish::VMs::Scripts.delete(script.id, actor)
    Hotdish::VMs::Scripts.find?(script.id).should be_nil
    expect_raises(Hotdish::VMs::Error, /built-in script/) { Hotdish::VMs::Scripts.delete(Hotdish::VMs::Scripts.baseline.id, actor) }
    Hotdish::VMs::Scripts.update(Hotdish::VMs::Scripts.baseline.id, "Guest baseline", "echo custom", actor).body.should eq("echo custom")
  end
end

describe Hotdish::VMs::Images do
  it "lists the seeded images and picks a default per arch" do
    Hotdish::VMs::Images.all.size.should eq(Hotdish::OsProfiles.all.size * 2 + 2)
    Hotdish::VMs::Images.all.count { |image| image.name.starts_with?("iso") }.should eq(2)
    Hotdish::VMs::Images.default_for("amd64").not_nil!.name.should eq("ubuntu-24.04")
    Hotdish::VMs::Images.default_for("arm64").not_nil!.name.should eq("ubuntu-24.04-arm64")
    Hotdish::VMs::Images.default_for("riscv").should be_nil
  end

  it "takes the arch from the host" do
    host = VMSpec::StubHost.new
    host.arch = "arm64"
    Hotdish::VMs::Images.arch_for(host).should eq("arm64")
  end

  it "converts to an image spec with the local path and username" do
    VMSpec.setup
    image = Hotdish::VMs::Images.default_for("amd64").not_nil!
    spec = Hotdish::VMs::Images.to_spec(image)
    spec.path.should eq(File.join(Hotdish::Paths.images, "noble-server-cloudimg-amd64.img"))
    spec.osinfo.should eq("ubuntu24.04")
    spec.username.should eq("ubuntu")
    spec.guest_agent_package.should eq("qemu-guest-agent")
    Hotdish::Settings.set("vm.username", "deploy")
    Hotdish::VMs::Images.to_spec(image).username.should eq("deploy")
    Hotdish::Settings.set("vm.username", "  ")
    Hotdish::VMs::Images.to_spec(image).username.should eq("ubuntu")
  end
end

describe Hotdish::VMs::ImageRefresher do
  it "is due only on the configured weekday and hour, once a day" do
    VMSpec.setup
    Hotdish::Settings.set("images.refresh_weekday", "3")
    Hotdish::Settings.set("images.refresh_hour", "4")
    wednesday = Time.local(2026, 12, 2, 4, 10)
    Hotdish::VMs::ImageRefresher.due?(wednesday).should be_true
    Hotdish::VMs::ImageRefresher.due?(Time.local(2026, 12, 3, 4, 10)).should be_false
    Hotdish::VMs::ImageRefresher.due?(Time.local(2026, 12, 2, 5, 10)).should be_false
  end

  it "enqueues a refresh per enabled image the host's arch can use and stores the sha" do
    host = VMSpec.setup
    ids = Hotdish::VMs::ImageRefresher.refresh_all(VMSpec.actor)
    ids.size.should eq(1)
    VMSpec.wait_idle
    host.calls.should eq(["refresh_image ubuntu-24.04"])
    image = Hotdish::VMs::Images.find_by_name?("ubuntu-24.04").not_nil!
    image.sha256.should eq("sha-ubuntu-24.04")
    image.refreshed_at.should_not be_nil
    Hotdish::VMs::Images.find_by_name?("ubuntu-24.04-arm64").not_nil!.sha256.should be_nil
    Hotdish::Jobs.find(ids.first).not_nil!.kind.should eq("image.refresh")
  end

  it "skips disabled images and runs once per day through tick" do
    host = VMSpec.setup
    Hotdish.db.writer.exec("UPDATE images SET enabled = 0")
    Hotdish::VMs::ImageRefresher.refresh_all(VMSpec.actor).should be_empty
    Hotdish.db.writer.exec("UPDATE images SET enabled = 1 WHERE name = 'ubuntu-24.04'")
    Hotdish::Settings.set("images.refresh_weekday", "3")
    Hotdish::Settings.set("images.refresh_hour", "4")
    time = Time.local(2026, 12, 2, 4, 10)
    Hotdish::VMs::ImageRefresher.tick(time).size.should eq(1)
    Hotdish::VMs::ImageRefresher.tick(time).should be_empty
    VMSpec.wait_idle
  end

  it "doesn't refresh again when the panel restarts within the refresh hour" do
    VMSpec.setup
    now = Time.local
    Hotdish::Settings.set("images.refresh_weekday", (now.day_of_week.value % 7).to_s)
    Hotdish::Settings.set("images.refresh_hour", now.hour.to_s)
    Hotdish::VMs::ImageRefresher.tick(now).size.should eq(1)
    VMSpec.wait_idle
    Hotdish::VMs::ImageRefresher.reset!
    Hotdish::VMs::ImageRefresher.tick(now).should be_empty
  end
end
