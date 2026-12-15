require "../spec_helper"
require "yaml"
require "./support/builders"
require "../../src/hotdish/local_host/local_host"

private def image_for(profile : Hotdish::OsProfiles::Profile, arch : String = "amd64") : Hotdish::HostTypes::ImageSpec
  download = profile.downloads[arch]
  Hotdish::HostTypes::ImageSpec.new(
    name: profile.image_name(arch),
    path: File.join(Hotdish::Paths.images, File.basename(download.url)),
    osinfo: profile.osinfo,
    family: profile.family,
    arch: arch,
    username: profile.default_user,
    guest_agent_package: profile.guest_agent_package,
    os_id: profile.id,
    admin_group: profile.admin_group,
    guest_agent_service: profile.guest_agent_service,
    unlock_guest_agent: profile.unlock_guest_agent,
    network_renderer: profile.network,
    osinfo_fallback: profile.osinfo_fallback,
    uefi: profile.uefi,
    source_url: download.url,
    checksum_url: download.checksum_url
  )
end

private def spec_for(profile : Hotdish::OsProfiles::Profile, arch : String = "amd64") : Hotdish::HostTypes::ProvisionSpec
  SpecSupport::Builders.spec.copy_with(image: image_for(profile, arch), username: profile.default_user)
end

describe Hotdish::OsProfiles do
  it "lists the supported systems with Ubuntu 24.04 first and as the default" do
    ids = Hotdish::OsProfiles.all.map(&.id)
    ids.first.should eq("ubuntu-24.04")
    Hotdish::OsProfiles.default.id.should eq("ubuntu-24.04")
    ids.should eq(%w(ubuntu-24.04 ubuntu-22.04 debian-13 debian-12 almalinux-10 almalinux-9 rocky-10 rocky-9 fedora-45))
    ids.uniq.size.should eq(ids.size)
  end

  it "publishes both arches over https with a checksum file for each system" do
    Hotdish::OsProfiles.all.each do |profile|
      profile.arches.sort.should eq(["amd64", "arm64"])
      profile.downloads.each_value do |download|
        download.url.should start_with("https://")
        download.checksum_url.should start_with("https://")
      end
    end
  end

  it "maps image names to systems, arm64 included" do
    Hotdish::OsProfiles.for_image?("debian-12-arm64").not_nil!.id.should eq("debian-12")
    Hotdish::OsProfiles.for_image?("ubuntu-24.04").not_nil!.label.should eq("Ubuntu 24.04 LTS")
    Hotdish::OsProfiles.for_image?("iso").should be_nil
    Hotdish::OsProfiles.find?("rocky-9").not_nil!.image_name("arm64").should eq("rocky-9-arm64")
  end

  it "keeps the per-system differences in the profile" do
    debian = Hotdish::OsProfiles.find?("debian-12").not_nil!
    debian.default_user.should eq("debian")
    debian.netplan?.should be_true
    debian.firewall.should eq("ufw")
    alma = Hotdish::OsProfiles.find?("almalinux-9").not_nil!
    alma.network_manager?.should be_true
    alma.firewalld?.should be_true
    alma.admin_group.should eq("wheel")
    alma.unlock_guest_agent.should be_true
    Hotdish::OsProfiles.find?("fedora-45").not_nil!.osinfo_fallback.should eq("fedora-unknown")
    Hotdish::OsProfiles.families.map(&.[0]).should eq(%w(ubuntu debian almalinux rocky fedora))
  end
end

describe "cloud-init per system" do
  Hotdish::OsProfiles.all.each do |profile|
    it "renders valid user-data and network-config for #{profile.id}" do
      rendered = Hotdish::LocalHost::CloudInit.render(spec_for(profile))
      data = YAML.parse(rendered[:user_data])
      user = data["users"][0]
      user["name"].as_s.should eq(profile.default_user)
      user["groups"].as_a.map(&.as_s).should eq([profile.admin_group])
      data["packages"].as_a.map(&.as_s).should eq([profile.guest_agent_package])
      data["runcmd"].as_a.map(&.as_s).should eq(["systemctl start #{profile.guest_agent_service}", "systemctl enable --now fstrim.timer"])
      data["write_files"][0]["content"].as_s.should eq("network: {config: disabled}\n")

      network = YAML.parse(rendered[:network_config])
      network["version"].as_i.should eq(2)
      eth = network["ethernets"]["eth0"]
      eth["match"]["macaddress"].as_s.should eq("52:54:00:aa:bb:10")
      eth["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24"])
      eth["routes"][0]["via"].as_s.should eq("10.77.0.1")
      eth["routes"][0]["to"].as_s.should eq(profile.netplan? ? "default" : "0.0.0.0/0")
      eth["nameservers"]["addresses"].as_a.map(&.as_s).should eq(["1.1.1.1", "9.9.9.9"])
      eth.as_h.has_key?("set-name").should eq(profile.netplan?)
    end
  end

  it "writes IPv6 routes NetworkManager and netplan both accept" do
    %w(ubuntu-24.04 almalinux-9).each do |id|
      profile = Hotdish::OsProfiles.find?(id).not_nil!
      spec = spec_for(profile)
      extra = Hotdish::HostTypes::AddressSpec.new("2a01:4f8::10", 128, "fe80::1", ["2606:4700:4700::1111"])
      spec = spec.copy_with(network: spec.network.copy_with(ipv6: extra))
      eth = YAML.parse(Hotdish::LocalHost::CloudInit.render(spec)[:network_config])["ethernets"]["eth0"]
      eth["addresses"].as_a.map(&.as_s).should eq(["10.77.0.10/24", "2a01:4f8::10/128"])
      eth["routes"].as_a.map { |route| route["to"].as_s }.should eq(profile.netplan? ? ["default", "default"] : ["0.0.0.0/0", "::/0"])
      eth["routes"][1]["on-link"].as_bool.should be_true
      eth["accept-ra"].as_bool.should be_false
    end
  end

  it "unlocks guest-exec and file writes on systems that block them by default" do
    data = YAML.parse(Hotdish::LocalHost::CloudInit.render(spec_for(Hotdish::OsProfiles.find?("rocky-9").not_nil!))[:user_data])
    script = data["bootcmd"][0].as_s
    script.should contain("FILTER_RPC_ARGS|BLACKLIST_RPC")
    script.should contain("(typepermissive virt_qemu_ga_t)")
    script.should contain("semodule -i /run/hotdish_qga.cil")
    script.should contain("systemctl try-restart qemu-guest-agent")
    script.lines.map(&.strip).reject(&.empty?).last.should eq("touch #{Hotdish::LocalHost::CloudInit::GUEST_AGENT_READY}")
  end

  it "leaves bootcmd out on Ubuntu and Debian" do
    %w(ubuntu-24.04 ubuntu-22.04 debian-12 debian-13).each do |id|
      data = YAML.parse(Hotdish::LocalHost::CloudInit.render(spec_for(Hotdish::OsProfiles.find?(id).not_nil!))[:user_data])
      data.as_h.has_key?(YAML::Any.new("bootcmd")).should be_false
    end
  end

  it "refuses a hostile admin group or service name" do
    spec = spec_for(Hotdish::OsProfiles.default)
    bad_group = spec.copy_with(image: spec.image.copy_with(admin_group: "sudo]\nruncmd: [reboot"))
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /admin group/) { Hotdish::LocalHost::CloudInit.render(bad_group) }
    bad_service = spec.copy_with(image: spec.image.copy_with(guest_agent_service: "qemu; reboot"))
    expect_raises(Hotdish::LocalHost::CloudInit::Error, /service/) { Hotdish::LocalHost::CloudInit.render(bad_service) }
  end
end

describe Hotdish::LocalHost::Parsers::Checksums do
  it "reads Debian SHA512SUMS" do
    text = File.read("#{__DIR__}/../fixtures/local_host/debian_sha512sums.txt")
    found = Hotdish::LocalHost::Parsers::Checksums.find_digest(text, "debian-12-genericcloud-amd64.qcow2").not_nil!
    found.algorithm.should eq("sha512")
    found.hex.size.should eq(128)
    Hotdish::LocalHost::Parsers::Checksums.find(text, "debian-12-genericcloud-amd64.qcow2").should be_nil
  end

  it "reads the BSD style CHECKSUM files from Rocky and Fedora, signature lines and all" do
    rocky = File.read("#{__DIR__}/../fixtures/local_host/rocky_checksum.txt")
    found = Hotdish::LocalHost::Parsers::Checksums.find_digest(rocky, "Rocky-9-GenericCloud-Base.latest.x86_64.qcow2").not_nil!
    found.algorithm.should eq("sha256")
    found.hex.should eq("4f88f4209de50813d8054ab97309e7169a580206a0c4ea04f375d36c4846d50e")
    fedora = File.read("#{__DIR__}/../fixtures/local_host/fedora_checksum.txt")
    Hotdish::LocalHost::Parsers::Checksums.find(fedora, "Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2").should eq("50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0")
  end

  it "reads the AlmaLinux CHECKSUM file" do
    alma = File.read("#{__DIR__}/../fixtures/local_host/alma_checksum.txt")
    Hotdish::LocalHost::Parsers::Checksums.find(alma, "AlmaLinux-9-GenericCloud-latest.x86_64.qcow2").should eq("8d1aefbea25472d141055c2aa0a9da383fae2a948d676de8a689b47f74c1ee5b")
  end

  it "ignores a digest whose length doesn't match its algorithm" do
    Hotdish::LocalHost::Parsers::Checksums.find_digest("SHA512 (a.img) = abcd\n", "a.img").should be_nil
  end
end

describe Hotdish::LocalHost::Parsers::OsinfoList do
  it "reads every id and alias" do
    ids = Hotdish::LocalHost::Parsers::OsinfoList.parse("almalinux10\ndebian13, debiantrixie\nfedora-unknown\n")
    ids.should contain("almalinux10")
    ids.should contain("debiantrixie")
    ids.should contain("fedora-unknown")
  end
end

describe Hotdish::LocalHost::VirtInstall do
  it "boots UEFI when the system needs it, and on arm64 always" do
    spec = spec_for(Hotdish::OsProfiles.default)
    args = Hotdish::LocalHost::VirtInstall.args(spec, "kvm", "/d.qcow2", "/s.iso", "/c.log")
    args.includes?("uefi").should be_false
    uefi = spec.copy_with(image: spec.image.copy_with(uefi: true))
    Hotdish::LocalHost::VirtInstall.args(uefi, "kvm", "/d.qcow2", "/s.iso", "/c.log").should contain("uefi")
    arm = spec_for(Hotdish::OsProfiles.default, "arm64")
    Hotdish::LocalHost::VirtInstall.args(arm, "kvm", "/d.qcow2", "/s.iso", "/c.log").should contain("uefi")
  end
end

describe "LocalHost osinfo fallback" do
  it "swaps in the fallback when libvirt doesn't know the id" do
    host = Hotdish::LocalHost.new(1, "local")
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("virt-install", ["--osinfo", "list"], stdout: "fedora-unknown\nlinux2022\n")
    reporter = Hotdish::Jobs::MemoryReporter.new
    spec = spec_for(Hotdish::OsProfiles.find?("fedora-45").not_nil!)
    host.with_known_osinfo(spec, reporter).image.osinfo.should eq("fedora-unknown")
  end

  it "keeps the id libvirt knows" do
    host = Hotdish::LocalHost.new(1, "local")
    Hotdish::Shell.runner.as(SpecSupport::FakeRunner).on("virt-install", ["--osinfo", "list"], stdout: "debian12, debianbookworm\n")
    spec = spec_for(Hotdish::OsProfiles.find?("debian-12").not_nil!)
    host.with_known_osinfo(spec, Hotdish::Jobs::MemoryReporter.new).image.osinfo.should eq("debian12")
  end

  it "asks libvirt again after a failed osinfo list" do
    host = Hotdish::LocalHost.new(1, "local")
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("virt-install", ["--osinfo", "list"], stderr: "busy", exit_code: 1)
    spec = spec_for(Hotdish::OsProfiles.find?("fedora-45").not_nil!)
    host.with_known_osinfo(spec, Hotdish::Jobs::MemoryReporter.new).image.osinfo.should eq("fedora45")
    runner.on("virt-install", ["--osinfo", "list"], stdout: "fedora-unknown\nlinux2022\n")
    host.with_known_osinfo(spec, Hotdish::Jobs::MemoryReporter.new).image.osinfo.should eq("fedora-unknown")
  end
end
