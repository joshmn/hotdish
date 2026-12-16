require "./support/all"
require "../../src/hotdish/isos"
require "../../src/hotdish/vms/iso_installs"

private def ready_iso(host : VMSpec::StubHost, name : String = "debian.iso") : Hotdish::Isos::Iso
  host.iso_files[name] = 1000_i64
  Hotdish::Isos.listing(host)
  Hotdish::Isos::Repo.find_by_name?(host.id, name).not_nil!
end

private def iso_params(iso : Hotdish::Isos::Iso, name : String = "inst01", system : String = "linux", drivers : Int64? = nil, firmware : String? = nil, tpm : Bool? = nil) : Hotdish::VMs::IsoInstalls::Params
  Hotdish::VMs::IsoInstalls::Params.new(name: name, iso_id: iso.id, vcpus: 2, ram_mb: 4096_i64, disk_gb: 40_i64, system: system, drivers_iso_id: drivers, firmware: firmware, tpm: tpm, protected: false)
end

private def audit_actions : Array(String)
  Hotdish.db.reader.query_all("SELECT action FROM audit_log ORDER BY id", as: String)
end

describe Hotdish::Isos do
  it "won't move the default folder while an ISO is still arriving on a host that follows it" do
    host = VMSpec.setup
    iso = ready_iso(host)
    Hotdish.db.writer.exec("UPDATE isos SET status = 'uploading' WHERE id = ?", iso.id)
    expect_raises(Hotdish::Isos::Error, /still on the way into \/var\/lib\/hotdish\/isos on /) do
      Hotdish::Isos.set_default_folder("/srv/media/isos", VMSpec.actor)
    end
    Hotdish::Isos.default_folder_problem("/srv/media/isos").not_nil!.should contain(iso.name)
    Hotdish::Isos.default_folder_problem("").should be_nil
    Hotdish::Isos.default_folder.should eq("/var/lib/hotdish/isos")
    Hotdish.db.writer.exec("UPDATE hosts SET iso_folder = '/data/isos' WHERE id = ?", host.id)
    Hotdish::Isos.set_default_folder("/srv/media/isos", VMSpec.actor)
    Hotdish::Isos.default_folder.should eq("/srv/media/isos")
  end

  it "uses the default folder until a server sets its own" do
    host = VMSpec.setup
    Hotdish::Isos.folder_for(host.id).should eq("/var/lib/hotdish/isos")
    Hotdish::Isos.set_default_folder("/srv/media/isos", VMSpec.actor)
    Hotdish::Isos.folder_for(host.id).should eq("/srv/media/isos")
    Hotdish::Isos.set_folder(host, "/data/isos", VMSpec.actor)
    Hotdish::Isos.folder_for(host.id).should eq("/data/isos")
    host.iso_folders.should eq(["/data/isos"])
    Hotdish::Isos.set_folder(host, "", VMSpec.actor)
    Hotdish::Isos.folder_for(host.id).should eq("/srv/media/isos")
    audit_actions.count("host.iso_folder").should eq(2)
  end

  it "refuses system folders, Hot Dish folders and old agents" do
    host = VMSpec.setup
    ["/etc", "/usr/lib/isos", "/var/lib/hotdish/host/isos", "/srv/../etc", "/", "isos"].each do |bad|
      expect_raises(Hotdish::Isos::Error) { Hotdish::Isos.set_folder(host, bad, VMSpec.actor) }
    end
    host.features = Set{"os_profiles"}
    expect_raises(Hotdish::Isos::Error, /agent is too old/) { Hotdish::Isos.set_folder(host, "/srv/isos", VMSpec.actor) }
    expect_raises(Hotdish::Isos::Error, /agent is too old/) { Hotdish::Isos.add_url(host, "https://example.com/a.iso", nil, nil, VMSpec.actor) }
    Hotdish::Isos.listing(host).error.should_not be_nil
  end

  it "downloads an ISO as a job and records its checksum" do
    host = VMSpec.setup
    iso, job_id = Hotdish::Isos.add_url(host, "https://cdimage.example.com/debian-13.1.0-amd64-netinst.iso", nil, "A" * 64, VMSpec.actor)
    iso.status.should eq("downloading")
    iso.name.should eq("debian-13.1.0-amd64-netinst.iso")
    VMSpec.wait_idle
    request = host.iso_downloads.last
    request.url.should eq("https://cdimage.example.com/debian-13.1.0-amd64-netinst.iso")
    request.sha256.should eq("a" * 64)
    request.folder.should eq("/var/lib/hotdish/isos")
    done = Hotdish::Isos::Repo.find!(iso.id)
    done.status.should eq("ready")
    done.size_bytes.should eq(1234)
    done.job_id.should eq(job_id)
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.subject.should eq(Hotdish::Jobs::Subject.iso(iso.id, "debian-13.1.0-amd64-netinst.iso"))
    job.actor.should eq(VMSpec.actor.name)
    Hotdish::Isos::Repo.delete(iso.id)
    Hotdish::Jobs.find(job_id).not_nil!.subject.id.should be_nil
    audit_actions.should contain("iso.download")
    audit_actions.should contain("iso.downloaded")
  end

  it "marks a failed download and keeps the reason" do
    host = VMSpec.setup
    host.iso_error = "not enough room"
    iso, _ = Hotdish::Isos.add_url(host, "https://example.com/big.iso", nil, nil, VMSpec.actor)
    VMSpec.wait_idle
    failed = Hotdish::Isos::Repo.find!(iso.id)
    failed.status.should eq("failed")
    failed.error.should eq("not enough room")
  end

  it "checks links, names and checksums before starting" do
    host = VMSpec.setup
    expect_raises(Hotdish::Isos::Error, /https/) { Hotdish::Isos.add_url(host, "http://example.com/a.iso", nil, nil, VMSpec.actor) }
    expect_raises(Hotdish::Isos::Error, /name/) { Hotdish::Isos.add_url(host, "https://example.com/a.iso", "../../etc/passwd", nil, VMSpec.actor) }
    expect_raises(Hotdish::Isos::Error, /checksum/) { Hotdish::Isos.add_url(host, "https://example.com/a.iso", nil, "abc", VMSpec.actor) }
    _, sha512 = Hotdish::Isos.parse_checksum("sha512:" + "b" * 128)
    sha512.should eq("b" * 128)
    host.iso_downloads.should be_empty
  end

  it "uploads in chunks, resumes the same upload and finishes it" do
    host = VMSpec.setup
    data = Random::Secure.random_bytes(3000)
    iso, offset = Hotdish::Isos.begin_upload(host, "custom.iso", 3000_i64, VMSpec.actor)
    offset.should eq(0)
    Hotdish::Isos.upload_chunk(iso, 0_i64, data[0, 1000]).should eq(1000)
    again, resumed = Hotdish::Isos.begin_upload(host, "custom.iso", 3000_i64, VMSpec.actor)
    again.id.should eq(iso.id)
    resumed.should eq(1000)
    Hotdish::Isos.upload_chunk(iso, 1000_i64, data[1000, 2000]).should eq(3000)
    done = Hotdish::Isos.finish_upload(iso, Digest::SHA256.hexdigest(data), VMSpec.actor)
    done.status.should eq("ready")
    done.sha256.should eq(Digest::SHA256.hexdigest(data))
    audit_actions.should contain("iso.uploaded")
  end

  it "cleans up a cancelled upload" do
    host = VMSpec.setup
    iso, _ = Hotdish::Isos.begin_upload(host, "custom.iso", 10_i64, VMSpec.actor)
    Hotdish::Isos.abort_upload(iso, VMSpec.actor)
    Hotdish::Isos::Repo.find?(iso.id).should be_nil
    host.iso_uploads.should be_empty
  end

  it "adds files it finds in the folder and forgets ones that went away" do
    host = VMSpec.setup
    host.iso_files["found.iso"] = 99_i64
    listing = Hotdish::Isos.listing(host)
    listing.isos.map(&.name).should eq(["found.iso"])
    listing.isos.first.source.should eq("found")
    host.iso_files.clear
    Hotdish::Isos.listing(host).isos.should be_empty
  end

  it "refuses to delete an ISO a VM still has in its CD drive, and allows it after the eject" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    expect_raises(Hotdish::Isos::InUse, /inst01 has debian.iso/) { Hotdish::Isos.delete(iso, VMSpec.actor) }
    expect_raises(Hotdish::Isos::Error, /Eject it before moving/) { Hotdish::Isos.set_folder(host, "/srv/isos", VMSpec.actor) }
    Hotdish::VMs::IsoInstalls.eject(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    Hotdish::Isos.delete(iso, VMSpec.actor)
    host.deleted_isos.should eq(["debian.iso"])
    Hotdish::Isos::Repo.find?(iso.id).should be_nil
  end
end

describe Hotdish::VMs::IsoInstalls do
  it "creates a VM from an ISO with a reserved address and the anti-spoofing filter details" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    vm, job_id = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    spec = host.iso_installs.last
    spec.name.should eq("inst01")
    spec.iso.should eq("debian.iso")
    spec.folder.should eq("/var/lib/hotdish/isos")
    spec.firmware.should eq("uefi")
    spec.osinfo.should eq("linux2022")
    spec.windows.should be_false
    spec.tpm.should be_false
    spec.cpu_mode.should eq("host-model")
    spec.network.address.should eq(vm.ip_address)
    spec.network.mac.should eq(vm.mac)
    created = Hotdish::VMs::Repo.find!(vm.id)
    created.status.should eq("ready")
    created.username.should eq("")
    Hotdish::VMs::GuestOs.iso?(created).should be_true
    install = Hotdish::VMs::IsoInstalls.find?(vm.id).not_nil!
    install.iso_name.should eq("debian.iso")
    install.agent_seen?.should be_false
    Hotdish::Jobs.recent(5, vm.id).map(&.id).should contain(job_id)
    expect_raises(Hotdish::VMs::UnsupportedOsError, /installed from an ISO/) { Hotdish::VMs::Service.change_ip(created, "10.0.0.9", VMSpec.actor) }
  end

  it "gives Windows 11 a TPM, UEFI and the drivers ISO" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host, "win11.iso")
    drivers = ready_iso(host, "virtio-win.iso")
    Hotdish::VMs::IsoInstalls.create(iso_params(iso, "win01", "windows-11", drivers.id), VMSpec.actor)
    VMSpec.wait_idle
    spec = host.iso_installs.last
    spec.windows.should be_true
    spec.tpm.should be_true
    spec.firmware.should eq("uefi")
    spec.osinfo.should eq("win11")
    spec.drivers_iso.should eq("virtio-win.iso")
  end

  it "refuses a TPM on BIOS, unknown systems, unready ISOs and old agents" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    expect_raises(Hotdish::VMs::ValidationError, /UEFI/) { Hotdish::VMs::IsoInstalls.create(iso_params(iso, system: "windows-11", firmware: "bios"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /pick what/) { Hotdish::VMs::IsoInstalls.create(iso_params(iso, system: "plan9"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /can't be the same ISO/) { Hotdish::VMs::IsoInstalls.create(iso_params(iso, drivers: iso.id), VMSpec.actor) }
    Hotdish.db.writer.exec("UPDATE isos SET status = 'uploading' WHERE id = ?", iso.id)
    expect_raises(Hotdish::VMs::ValidationError, /isn't ready/) { Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor) }
    Hotdish.db.writer.exec("UPDATE isos SET status = 'ready' WHERE id = ?", iso.id)
    host.features = Set{"os_profiles"}
    expect_raises(Hotdish::VMs::ValidationError, /agent is too old/) { Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor) }
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").should eq(0)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips WHERE vm_id IS NOT NULL").should eq(0)
  end

  it "marks the VM failed and keeps the address when the host can't create it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    host.provision_error = "virt-install exploded"
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
  end

  it "won't move a VM until its ISO is ejected" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    second = VMSpec::StubHost.new(2_i64, "pv2", 65536_i64, 0_i64)
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
    Hotdish::Hosts.register(second)
    VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
    plan = Hotdish::VMs::Move.check(Hotdish::VMs::Repo.find!(vm.id), 2_i64, probe: false)
    plan.problems.should contain("inst01 still has an ISO in its CD drive. Eject it first, since the ISO stays on this host")
    Hotdish::VMs::IsoInstalls.eject(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    Hotdish::VMs::Move.check(Hotdish::VMs::Repo.find!(vm.id), 2_i64, probe: false).problems.any?(&.includes?("CD drive")).should be_false
  end

  it "ejects the ISO and records it" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    ejected = Hotdish::VMs::IsoInstalls.eject(Hotdish::VMs::Repo.find!(vm.id), VMSpec.actor)
    ejected.should eq(["/var/lib/hotdish/isos/debian.iso"])
    host.ejected.should eq(["inst01"])
    Hotdish::VMs::IsoInstalls.find?(vm.id).not_nil!.ejected?.should be_true
    audit_actions.should contain("vm.eject_iso")
  end

  it "notices the guest agent the first time it answers, once" do
    host = VMSpec.setup
    VMSpec.seed_pool
    iso = ready_iso(host)
    vm, _ = Hotdish::VMs::IsoInstalls.create(iso_params(iso), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::IsoAgent.pending_names(host.id).should eq(Set{"inst01"})
    Hotdish::VMs::IsoAgent.answered(host.id, "inst01").should be_true
    Hotdish::VMs::IsoAgent.answered(host.id, "inst01").should be_false
    Hotdish::VMs::IsoAgent.pending_names(host.id).should be_empty
    Hotdish::VMs::IsoAgent.summary(vm.id).not_nil![:guest_agent].should be_true
    audit_actions.count("vm.guest_agent_found").should eq(1)
  end

  it "works out netmasks" do
    Hotdish::VMs::IsoInstalls.netmask(24).should eq("255.255.255.0")
    Hotdish::VMs::IsoInstalls.netmask(29).should eq("255.255.255.248")
    Hotdish::VMs::IsoInstalls.netmask(32).should eq("255.255.255.255")
  end

  it "says so instead of skipping the check when an upload is given a sha512" do
    host = VMSpec.setup
    iso, _ = Hotdish::Isos.begin_upload(host, "custom.iso", 4_i64, VMSpec.actor)
    Hotdish::Isos.upload_chunk(iso, 0_i64, "data".to_slice)
    expect_raises(Hotdish::Isos::Error, /only be checked against a sha256/) { Hotdish::Isos.finish_upload(iso, "a" * 128, VMSpec.actor) }
    Hotdish::Isos.finish_upload(iso, nil, VMSpec.actor).status.should eq("ready")
  end

  it "won't move the folder while an ISO is still being uploaded into it" do
    host = VMSpec.setup
    iso, _ = Hotdish::Isos.begin_upload(host, "custom.iso", 4_i64, VMSpec.actor)
    expect_raises(Hotdish::Isos::Error, /custom.iso is still on the way/) { Hotdish::Isos.set_folder(host, "/srv/isos", VMSpec.actor) }
    Hotdish::Isos.abort_upload(iso, VMSpec.actor)
    Hotdish::Isos.set_folder(host, "/srv/isos", VMSpec.actor).should eq("/srv/isos")
  end
end
