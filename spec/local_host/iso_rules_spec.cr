require "../spec_helper"
require "../../src/hotdish/isos/rules"

private alias Rules = Hotdish::IsoRules

describe Hotdish::IsoRules do
  it "accepts plain folders of their own" do
    ["/var/lib/hotdish/isos", "/srv/isos", "/mnt/data/isos/", "/data/iso_library", "/var/lib/libvirt/images/isos"].each do |good|
      Rules.check_folder!(good).should eq(good.rstrip('/'))
    end
  end

  it "refuses system folders, Hot Dish folders, broad folders and odd paths" do
    bad = [
      "/", "/etc", "/etc/isos", "/usr/share/isos", "/boot/isos", "/dev/sda", "/proc/self", "/root/isos", "/home/me/isos",
      "/tmp/isos", "/var/log/isos", "/var/lib/hotdish/host", "/var/lib/hotdish/host/disks", "/var/lib/hotdish/controller/x",
      "/etc/hotdish/isos", "/usr/local/lib/hotdish/isos", "/var/lib/libvirt/qemu/isos", "/var/lib/hotdish", "/srv", "/var/lib",
      "relative/isos", "/srv/../etc", "/srv/./isos", "/srv//isos", "/srv/is os", "/srv/$(id)", "/srv/`id`", "/srv/a;b", "/srv/.hidden",
      "/srv/isos\n/etc",
    ]
    accepted = bad.reject do |path|
      Rules.check_folder!(path)
      false
    rescue Rules::Refused
      true
    end
    accepted.should be_empty
  end

  it "only takes plain ISO file names" do
    Rules.check_name!("debian-13.1.0-amd64-netinst.iso").should eq("debian-13.1.0-amd64-netinst.iso")
    Rules.check_name!("Win11_24H2_English_x64.iso").should eq("Win11_24H2_English_x64.iso")
    ["../x.iso", "x.img", ".x.iso", "a b.iso", "a..b.iso", "a/b.iso", "-rf.iso"].each do |bad|
      expect_raises(Rules::Refused) { Rules.check_name!(bad) }
    end
  end

  it "works out a safe name from a link" do
    Rules.name_from_url("https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/debian-13.1.0-amd64-netinst.iso").should eq("debian-13.1.0-amd64-netinst.iso")
    Rules.name_from_url("https://example.com/download?file=x").should eq("download.iso")
    Rules.name_from_url("https://example.com/My%20Disc.ISO").should eq("My-Disc.iso")
    Rules.name_from_url("https://example.com/../../etc/passwd").should eq("passwd.iso")
    Rules.name_from_url("https://example.com/").should eq("")
  end

  it "checks upload ids" do
    Rules.check_upload_id!("a" * 32).should eq("a" * 32)
    expect_raises(Rules::Refused) { Rules.check_upload_id!("../../etc/passwd") }
  end
end
