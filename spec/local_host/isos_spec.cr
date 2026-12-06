require "../spec_helper"
require "./support/harness"

private def iso_harness : {SpecSupport::Harness, String}
  harness = SpecSupport::Harness.new
  Hotdish::IsoRules.system_paths = Hotdish::IsoRules::SYSTEM_PATHS.reject { |path| path == "/tmp" || path == "/var/tmp" }
  folder = File.join(File.realpath(harness.root), "isos")
  harness.runner.on("df", stdout: "1B-blocks Avail\n1000000000000 500000000000\n")
  harness.runner.handle do |command, args, _|
    next unless command == "sudo"
    index = args.index("iso-folder")
    next unless index
    Dir.mkdir_p(args[index + 1])
    SpecSupport::ScriptedRunner.result("#{args[index + 1]}\n")
  end
  harness.runner.handle do |command, args, _|
    next unless command == "sudo"
    index = args.index("iso-place")
    next unless index
    target = File.join(args[index + 1], args[index + 3])
    File.rename(args[index + 2], target)
    SpecSupport::ScriptedRunner.result("#{File.size(target)}\n")
  end
  harness.runner.handle do |command, args, _|
    next unless command == "sudo"
    index = args.index("iso-remove")
    next unless index
    File.delete?(File.join(args[index + 1], args[index + 2]))
    SpecSupport::ScriptedRunner.result("removed\n")
  end
  {harness, folder}
end

private def upload_id : String
  Random::Secure.hex(16)
end

describe "Hotdish::LocalHost ISOs" do
  after_each { Hotdish::IsoRules.system_paths = Hotdish::IsoRules::SYSTEM_PATHS.dup }

  it "asks the helper to make the folder and checks the result itself" do
    harness, folder = iso_harness
    harness.host.prepare_iso_folder(folder).should eq(folder)
    call = harness.runner.calls.find!(&.args.includes?("iso-folder"))
    call.args.should eq(["-n", Hotdish::Paths.helper, "iso-folder", folder])
  end

  it "refuses system and Hot Dish folders before calling the helper" do
    harness, _folder = iso_harness
    ["/etc/isos", "/usr/share/isos", "/", "relative/isos", "/srv/../etc", "/srv/with space", "/srv/$(reboot)", Hotdish::Paths.host + "/isos", Hotdish::Paths.controller].each do |bad|
      expect_raises(Hotdish::Host::Error) { harness.host.prepare_iso_folder(bad) }
    end
    harness.runner.calls.select(&.args.includes?("iso-folder")).should be_empty
  end

  it "lists only real ISO files and skips symlinks, folders and other names" do
    harness, folder = iso_harness
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "debian.iso"), "x" * 10)
    File.write(File.join(folder, "notes.txt"), "x")
    Dir.mkdir_p(File.join(folder, "nested.iso"))
    File.symlink("/etc/passwd", File.join(folder, "passwd.iso"))
    listing = harness.host.iso_folder(folder)
    listing.files.map(&.name).should eq(["debian.iso"])
    listing.files.first.size_bytes.should eq(10)
  end

  it "refuses an ISO folder that goes through a symlink" do
    harness, folder = iso_harness
    real = File.join(File.realpath(harness.root), "real")
    Dir.mkdir_p(real)
    File.symlink(real, folder)
    harness.host.iso_folder(File.join(folder, "inner")).files.should be_empty
    expect_raises(Hotdish::Host::Error, /symlink/) { harness.host.iso_folder(folder) }
  end

  it "uploads in chunks, resumes, checks the sha256 and hands the file to the helper" do
    harness, folder = iso_harness
    id = upload_id
    data = Random::Secure.random_bytes(10_000)
    upload = Hotdish::HostTypes::IsoUpload.new(folder, id, "small.iso", data.size.to_i64)
    harness.host.start_iso_upload(upload).should eq(0)
    harness.host.iso_upload_chunk(id, 0_i64, data[0, 4000]).should eq(4000)
    harness.host.iso_upload_chunk(id, 0_i64, data[0, 4000]).should eq(4000)
    expect_raises(Hotdish::Host::Error, /has to start there/) { harness.host.iso_upload_chunk(id, 5000_i64, data[5000, 10]) }
    harness.host.start_iso_upload(upload).should eq(4000)
    expect_raises(Hotdish::Host::Error, /isn't done/) { harness.host.finish_iso_upload(upload, nil) }
    harness.host.iso_upload_chunk(id, 4000_i64, data[4000, 6000]).should eq(10_000)
    expect_raises(Hotdish::Host::Error, /goes past/) { harness.host.iso_upload_chunk(id, 10_000_i64, data[0, 1]) }
    added = harness.host.finish_iso_upload(upload, Digest::SHA256.hexdigest(data))
    added.size_bytes.should eq(10_000)
    added.sha256.should eq(Digest::SHA256.hexdigest(data))
    File.read(File.join(folder, "small.iso")).to_slice.should eq(data)
    place = harness.runner.calls.find!(&.args.includes?("iso-place"))
    place.args[3].should eq(folder)
    place.args[4].should start_with(File.join(Hotdish::Paths.scratch, "isos", "upload-#{id}"))
    place.args[5].should eq("small.iso")
    Dir.children(File.join(Hotdish::Paths.scratch, "isos")).should be_empty
  end

  it "throws an upload away when its checksum is wrong" do
    harness, folder = iso_harness
    id = upload_id
    upload = Hotdish::HostTypes::IsoUpload.new(folder, id, "bad.iso", 4_i64)
    harness.host.start_iso_upload(upload)
    harness.host.iso_upload_chunk(id, 0_i64, "abcd".to_slice)
    expect_raises(Hotdish::Host::Error, /thrown away/) { harness.host.finish_iso_upload(upload, "0" * 64) }
    Dir.children(File.join(Hotdish::Paths.scratch, "isos")).should be_empty
    harness.runner.calls.select(&.args.includes?("iso-place")).should be_empty
  end

  it "refuses bad names, bad upload ids and oversized uploads" do
    harness, folder = iso_harness
    ["../x.iso", "x.img", ".hidden.iso", "a b.iso", "a..b.iso", "/etc/x.iso"].each do |bad|
      expect_raises(Hotdish::Host::Error) { harness.host.start_iso_upload(Hotdish::HostTypes::IsoUpload.new(folder, upload_id, bad, 10_i64)) }
    end
    expect_raises(Hotdish::Host::Error, /isn't valid/) { harness.host.iso_upload_chunk("../../etc/passwd", 0_i64, Bytes.new(1)) }
    expect_raises(Hotdish::Host::Error, /allows for one ISO/) { harness.host.start_iso_upload(Hotdish::HostTypes::IsoUpload.new(folder, upload_id, "huge.iso", Hotdish::IsoRules::MAX_BYTES + 1)) }
    expect_raises(Hotdish::Host::Error, /at most/) { harness.host.iso_upload_chunk(upload_id, 0_i64, Bytes.new(Hotdish::IsoRules::CHUNK_BYTES + 1)) }
  end

  it "won't start an upload over an ISO that's already there" do
    harness, folder = iso_harness
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "taken.iso"), "x")
    expect_raises(Hotdish::Host::Error, /already in/) { harness.host.start_iso_upload(Hotdish::HostTypes::IsoUpload.new(folder, upload_id, "taken.iso", 10_i64)) }
  end

  it "refuses downloads from loopback, link-local, plain http and private names it can't resolve safely" do
    harness, folder = iso_harness
    ["https://127.0.0.1/x.iso", "https://169.254.169.254/latest/x.iso", "https://[::1]/x.iso", "http://example.com/x.iso", "ftp://example.com/x.iso"].each do |url|
      expect_raises(Hotdish::Host::Error) { harness.host.download_iso(Hotdish::HostTypes::IsoDownload.new(folder, "x.iso", url), harness.reporter) }
    end
    staging = File.join(Hotdish::Paths.scratch, "isos")
    (Dir.exists?(staging) ? Dir.children(staging) : [] of String).should be_empty
  end

  it "won't delete an ISO a domain still has in its CD drive" do
    harness, folder = iso_harness
    Dir.mkdir_p(folder)
    File.write(File.join(folder, "busy.iso"), "x")
    harness.runner.on("virsh", "-c", "qemu:///system", "list", "--all", "--name", stdout: "web01\n")
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "domblklist"
      SpecSupport::ScriptedRunner.result("Type   Device   Target   Source\n------------------------------------\nfile   disk     vda      /d/web01.qcow2\nfile   cdrom    sda      #{File.join(folder, "busy.iso")}\n")
    end
    expect_raises(Hotdish::Host::Error, /web01 still has busy.iso/) { harness.host.delete_iso(folder, "busy.iso") }
    File.exists?(File.join(folder, "busy.iso")).should be_true
  end
end

describe Hotdish::LocalHost::IsoInstall do
  network = Hotdish::HostTypes::NetworkSpec.new("br0", "52:54:00:AA:BB:CC", "203.0.113.10", 24, "203.0.113.1", ["1.1.1.1"])
  base = Hotdish::HostTypes::IsoInstallSpec.new("win01", 4, 8192_i64, 80_i64, "/srv/isos", "win11.iso", nil, network, "uefi", "win11", true, true, "kvm")

  it "uses host-model on kvm unless the spec asks for host-passthrough" do
    args = Hotdish::LocalHost::IsoInstall.args(base, "amd64", "kvm", "/d/win01.qcow2", "/srv/isos/win11.iso", nil, "/c/win01.log")
    args[args.index!("--cpu") + 1].should eq("host-model")
    args = Hotdish::LocalHost::IsoInstall.args(base.copy_with(cpu_mode: "host-passthrough"), "amd64", "kvm", "/d/win01.qcow2", "/srv/isos/win11.iso", nil, "/c/win01.log")
    args[args.index!("--cpu") + 1].should eq("host-passthrough")
  end

  it "boots Windows from the ISO first with secure boot, a TPM and Hyper-V enlightenments" do
    args = Hotdish::LocalHost::IsoInstall.args(base, "amd64", "kvm", "/d/win01.qcow2", "/srv/isos/win11.iso", "/srv/isos/virtio-win.iso", "/c/win01.log")
    args.should contain("--import")
    args.should contain("path=/d/win01.qcow2,format=qcow2,bus=virtio,boot.order=2")
    args.should contain("path=/srv/isos/win11.iso,device=cdrom,readonly=on,boot.order=1")
    args.should contain("path=/srv/isos/virtio-win.iso,device=cdrom,readonly=on")
    args[args.index!("--boot") + 1].should eq(Hotdish::LocalHost::IsoInstall::SECURE_BOOT)
    args[args.index!("--tpm") + 1].should contain("model=tpm-crb")
    args[args.index!("--features") + 1].should contain("hyperv.relaxed.state=on")
    args[args.index!("--clock") + 1].should contain("hypervclock_present=yes")
    args[args.index!("--network") + 1].should eq("bridge=br0,mac=52:54:00:aa:bb:cc,model=virtio")
    args[args.index!("--graphics") + 1].should eq("vnc,listen=127.0.0.1")
  end

  it "gives Windows without the drivers ISO devices it has drivers for" do
    args = Hotdish::LocalHost::IsoInstall.args(base, "amd64", "kvm", "/d/win01.qcow2", "/srv/isos/win11.iso", nil, "/c/win01.log")
    args.should contain("path=/d/win01.qcow2,format=qcow2,bus=sata,boot.order=2")
    args[args.index!("--network") + 1].should end_with("model=e1000e")
  end

  it "turns secure boot off for Linux on UEFI and leaves BIOS alone" do
    linux = base.copy_with(windows: false, tpm: false, osinfo: "debian12")
    args = Hotdish::LocalHost::IsoInstall.args(linux, "amd64", "kvm", "/d/a.qcow2", "/i/a.iso", nil, "/c/a.log")
    args[args.index!("--boot") + 1].should eq(Hotdish::LocalHost::IsoInstall::PLAIN_UEFI)
    args.includes?("--tpm").should be_false
    args.includes?("--features").should be_false
    bios = Hotdish::LocalHost::IsoInstall.args(linux.copy_with(firmware: "bios"), "amd64", "kvm", "/d/a.qcow2", "/i/a.iso", nil, "/c/a.log")
    bios.includes?("--boot").should be_false
  end

  it "always uses UEFI on arm64, with a tis TPM and no Hyper-V" do
    args = Hotdish::LocalHost::IsoInstall.args(base.copy_with(firmware: "bios"), "arm64", "qemu", "/d/a.qcow2", "/i/a.iso", nil, "/c/a.log")
    args[args.index!("--boot") + 1].should eq(Hotdish::LocalHost::IsoInstall::PLAIN_UEFI)
    args[args.index!("--tpm") + 1].should contain("model=tpm-tis")
    args.includes?("--features").should be_false
    args.should contain("tablet,bus=usb")
  end

  it "ejects every CD and boots from the disk" do
    xml = <<-XML
      <domain type="kvm"><name>win01</name>
        <os firmware="efi"><type arch="x86_64">hvm</type><boot dev="cdrom"/></os>
        <devices>
          <disk type="file" device="disk"><source file="/d/win01.qcow2"/><target dev="vda" bus="virtio"/><boot order="2"/></disk>
          <disk type="file" device="cdrom"><source file="/srv/isos/win11.iso"/><target dev="sda" bus="sata"/><readonly/><boot order="1"/></disk>
          <disk type="file" device="cdrom"><source file="/srv/isos/virtio-win.iso"/><target dev="sdb" bus="sata"/><readonly/></disk>
          <interface type="bridge"><mac address="52:54:00:aa:bb:cc"/><boot order="3"/></interface>
        </devices>
      </domain>
      XML
    rewritten, ejected = Hotdish::LocalHost::IsoInstall.ejected(xml)
    ejected.should eq(["/srv/isos/win11.iso", "/srv/isos/virtio-win.iso"])
    doc = XML.parse(rewritten)
    doc.xpath_nodes("//disk[@device='cdrom']/source").size.should eq(0)
    doc.xpath_nodes("//boot").size.should eq(0)
    doc.xpath_node("//disk[@device='disk']/source").not_nil!["file"].should eq("/d/win01.qcow2")
  end

  it "falls back to an osinfo libvirt knows" do
    Hotdish::LocalHost::IsoInstall.fallback_osinfo("win2k25", Set{"win11", "win10"}).should eq("win11")
    Hotdish::LocalHost::IsoInstall.fallback_osinfo("linux2024", Set{"linux2020", "generic"}).should eq("linux2020")
    Hotdish::LocalHost::IsoInstall.fallback_osinfo("freebsd14.0", Set{"generic"}).should eq("generic")
    Hotdish::LocalHost::IsoInstall.fallback_osinfo("generic", Set{"linux2020"}).should eq("detect=on,require=off")
  end
end
