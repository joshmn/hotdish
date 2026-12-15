require "./support/all"

class ImageLibraryHost < VMSpec::StubHost
  property image_files = [] of Hotdish::HostTypes::ImageFile
  getter fetched = [] of Hotdish::HostTypes::ImageSpec
  getter deleted_images = [] of String

  def list_images : Array(Hotdish::HostTypes::ImageFile)
    raise Hotdish::Host::Error.new(images_refusal) unless supports?("images")
    @image_files
  end

  def fetch_image(image : Hotdish::HostTypes::ImageSpec, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::ImageFile
    @fetched << image
    file = Hotdish::HostTypes::ImageFile.new(File.basename(image.path), 1000_i64, 1_i64, "ab" * 32)
    @image_files << file
    file
  end

  def delete_image(file : String) : Nil
    @deleted_images << file
    @image_files.reject! { |entry| entry.file == file }
  end
end

private def library_host : ImageLibraryHost
  host = VMSpec.setup(ImageLibraryHost.new)
  host.features = Set{"os_profiles", "isos", "images"}
  VMSpec.seed_pool
  host
end

private def make(name : String, os : String? = nil) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, protect: false, os: os), VMSpec.actor)
  VMSpec.wait_idle
  Hotdish::VMs::Repo.find!(vm.id)
end

private def custom_input(name : String = "Golden web", like : String = "rhel", arch : String = "amd64", checksum : String = "a" * 64, url : String = "https://images.example.com/golden-web.qcow2") : Hotdish::VMs::CustomImages::Input
  Hotdish::VMs::CustomImages::Input.new(name, url, checksum, arch, like)
end

private def audits(action : String, result : String = "ok") : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ? AND result = ?", action, result).as(Int64)
end

describe Hotdish::VMs::Systems do
  it "lists every built-in system with the default marked" do
    VMSpec.setup
    systems = Hotdish::VMs::Systems.all
    systems.map(&.id).should eq(Hotdish::OsProfiles.all.map(&.id))
    systems.count(&.default?).should eq(1)
    systems.find!(&.default?).id.should eq("ubuntu-24.04")
    systems.all?(&.enabled?).should be_true
  end

  it "turns a system off everywhere it's offered and back on" do
    VMSpec.setup
    Hotdish::VMs::Systems.set_enabled("debian-12", false, VMSpec.actor)
    Hotdish::VMs::Systems.offered.map(&.id).should_not contain("debian-12")
    Hotdish::VMs::Images.find_by_name?("debian-12").not_nil!.enabled?.should be_false
    Hotdish::VMs::Images.find_by_name?("debian-12-arm64").not_nil!.enabled?.should be_false
    audits("os.disable").should eq(1)
    Hotdish::VMs::Systems.set_enabled("debian-12", true, VMSpec.actor)
    Hotdish::VMs::Systems.offered.map(&.id).should contain("debian-12")
  end

  it "won't turn off the default or the last system" do
    VMSpec.setup
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Systems.set_enabled("ubuntu-24.04", false, VMSpec.actor) }
    error.message.to_s.should contain("Ubuntu 24.04 LTS is the default for new VMs")
    Hotdish::OsProfiles.all.each do |profile|
      next if profile.id == "ubuntu-24.04"
      Hotdish::VMs::Systems.set_enabled(profile.id, false, VMSpec.actor)
    end
    Hotdish::VMs::Systems.set_default("ubuntu-24.04", VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /default/) { Hotdish::VMs::Systems.set_enabled("ubuntu-24.04", false, VMSpec.actor) }
    audits("os.disable", "failed").should eq(2)
  end

  it "won't make a turned-off system the default and keeps vm.image in sync" do
    VMSpec.setup
    Hotdish::VMs::Systems.set_enabled("rocky-9", false, VMSpec.actor)
    expect_raises(Hotdish::VMs::ValidationError, /turned off/) { Hotdish::VMs::Systems.set_default("rocky-9", VMSpec.actor) }
    Hotdish::VMs::Systems.set_default("debian-13", VMSpec.actor)
    Hotdish::Settings.string("vm.image").should eq("debian-13")
    Hotdish::VMs::Images.default_for("amd64").not_nil!.name.should eq("debian-13")
  end

  it "refuses a turned-off system by id when creating, but reinstalls a VM that already runs it" do
    library_host
    vm = make("web01", "debian-12")
    Hotdish::VMs::Systems.set_enabled("debian-12", false, VMSpec.actor)
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params("web02", protect: false, os: "debian-12"), VMSpec.actor) }
    error.message.to_s.should eq("Debian 12 (bookworm) is turned off. Turn it on under Images or pick a different system")
    Hotdish::VMs::Service.reinstall(vm, Hotdish::VMs::Service::ReinstallParams.new, "web01", VMSpec.actor).should be > 0
    VMSpec.wait_idle
    other = make("web03")
    expect_raises(Hotdish::VMs::ValidationError, /turned off/) do
      Hotdish::VMs::Service.reinstall(other, Hotdish::VMs::Service::ReinstallParams.new(os: "debian-12"), "web03", VMSpec.actor)
    end
  end
end

describe Hotdish::VMs::CustomImages do
  it "adds an image that behaves like the family it was given" do
    library_host
    image = Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    image.name.should eq("custom-golden-web")
    image.custom?.should be_true
    image.label.should eq("Golden web")
    image.checksum.should eq("sha256:#{"a" * 64}")
    image.family.should eq("almalinux")
    image.default_username.should eq("cloud-user")
    image.local_path.should match(/\Aimages\/custom-golden-web-[0-9a-f]{12}\.img\z/)
    Hotdish::VMs::Images.profile_for(image).not_nil!.network_manager?.should be_true
    choice = Hotdish::VMs::Systems.find!("custom-golden-web")
    choice.group_label.should eq("Your images")
    choice.arches.should eq(["amd64"])
    audits("image.custom_add").should eq(1)
  end

  it "needs a name, an https link, a checksum, an arch and a family" do
    VMSpec.setup
    expect_raises(Hotdish::VMs::ValidationError, /give the image a name/) { Hotdish::VMs::CustomImages.add(custom_input(name: " "), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /https/) { Hotdish::VMs::CustomImages.add(custom_input(url: "http://example.com/a.img"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /checksum/) { Hotdish::VMs::CustomImages.add(custom_input(checksum: ""), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /64 hex/) { Hotdish::VMs::CustomImages.add(custom_input(checksum: "abc"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /amd64 or arm64/) { Hotdish::VMs::CustomImages.add(custom_input(arch: "riscv"), VMSpec.actor) }
    expect_raises(Hotdish::VMs::ValidationError, /ubuntu, debian or rhel/) { Hotdish::VMs::CustomImages.add(custom_input(like: "windows"), VMSpec.actor) }
    Hotdish::VMs::CustomImages.add(custom_input(checksum: "SHA512:#{"B" * 128}"), VMSpec.actor).checksum.should eq("sha512:#{"b" * 128}")
    expect_raises(Hotdish::VMs::ValidationError, /already/) { Hotdish::VMs::CustomImages.add(custom_input(name: "golden WEB"), VMSpec.actor) }
  end

  it "makes VMs from it with its checksum, user and label" do
    host = library_host
    Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    vm = make("web01", "custom-golden-web")
    spec = host.provisioned.last
    spec.image.checksum.should eq("sha256:#{"a" * 64}")
    spec.image.checksum_url.should eq("")
    spec.image.source_url.should eq("https://images.example.com/golden-web.qcow2")
    spec.image.network_renderer.should eq("networkmanager")
    spec.username.should eq("cloud-user")
    Hotdish::VMs::GuestOs.label_for(vm).should eq("Golden web")
  end

  it "refuses custom images on a server whose agent is too old" do
    host = library_host
    host.features = Set{"os_profiles", "isos"}
    Hotdish::VMs::CustomImages.add(custom_input(like: "ubuntu"), VMSpec.actor)
    error = expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false, os: "custom-golden-web"), VMSpec.actor) }
    error.message.to_s.should contain("its agent is too old to download your own images")
  end

  it "only downloads again when the link or checksum changes" do
    VMSpec.setup
    image = Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    renamed = Hotdish::VMs::CustomImages.update(image, Hotdish::VMs::CustomImages::Input.new("Golden web 2", nil, nil), VMSpec.actor)
    renamed.local_path.should eq(image.local_path)
    renamed.name.should eq("custom-golden-web")
    moved = Hotdish::VMs::CustomImages.update(renamed, Hotdish::VMs::CustomImages::Input.new(nil, "https://images.example.com/v2.qcow2", nil), VMSpec.actor)
    moved.local_path.should_not eq(image.local_path)
    expect_raises(Hotdish::VMs::ValidationError, /family can't change/) do
      Hotdish::VMs::CustomImages.update(moved, Hotdish::VMs::CustomImages::Input.new(nil, nil, nil, nil, "ubuntu"), VMSpec.actor)
    end
    audits("image.custom_edit").should eq(2)
  end

  it "won't delete an image VMs were made from or the default" do
    library_host
    image = Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    vm = make("web01", "custom-golden-web")
    error = expect_raises(Hotdish::VMs::ImageInUseError) { Hotdish::VMs::CustomImages.delete(image, VMSpec.actor) }
    error.message.to_s.should eq("web01 was made from Golden web. Delete or reinstall it with another system first")
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm.id)
    Hotdish::VMs::Systems.set_default("custom-golden-web", VMSpec.actor)
    expect_raises(Hotdish::VMs::ImageInUseError, /default/) { Hotdish::VMs::CustomImages.delete(image, VMSpec.actor) }
    Hotdish::VMs::Systems.set_default("ubuntu-24.04", VMSpec.actor)
    Hotdish::VMs::CustomImages.delete(image, VMSpec.actor)
    Hotdish::VMs::Images.find?(image.id).should be_nil
    audits("image.custom_delete").should eq(1)
    audits("image.custom_delete", "failed").should eq(2)
  end

  it "can be switched off like a built-in system" do
    library_host
    Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    Hotdish::VMs::Systems.set_enabled("custom-golden-web", false, VMSpec.actor)
    Hotdish::VMs::Systems.offered.map(&.id).should_not contain("custom-golden-web")
    expect_raises(Hotdish::VMs::ValidationError, /turned off/) { Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false, os: "custom-golden-web"), VMSpec.actor) }
  end
end

describe Hotdish::VMs::HostImages do
  it "lists downloaded, missing and leftover files with the VMs that use them" do
    host = library_host
    vm = make("web01", "debian-12")
    Hotdish::VMs::Systems.set_enabled("fedora-45", false, VMSpec.actor)
    host.image_files = [
      Hotdish::HostTypes::ImageFile.new("debian-12-genericcloud-amd64.qcow2", 400_i64, 10_i64, "cd" * 32, nil, "https://cloud.debian.org/x", "Tue, 02 Dec 2026 10:00:00 GMT", 20_i64),
      Hotdish::HostTypes::ImageFile.new("stray.img", 5_i64, 30_i64),
    ]
    listing = Hotdish::VMs::HostImages.listing(host)
    listing.error.should be_nil
    debian = listing.rows.find! { |row| row.os_id == "debian-12" }
    debian.state.should eq("downloaded")
    debian.used_by.should eq([vm.name])
    debian.downloaded_at.should eq(20)
    debian.published.should eq("Tue, 02 Dec 2026 10:00:00 GMT")
    listing.rows.find! { |row| row.os_id == "ubuntu-24.04" }.state.should eq("missing")
    listing.rows.find! { |row| row.os_id == "ubuntu-24.04" }.rescue_for.should eq([vm.name])
    listing.rows.any? { |row| row.os_id == "fedora-45" }.should be_false
    listing.rows.find! { |row| row.file == "stray.img" }.state.should eq("unused")
    listing.rows.any? { |row| row.arch == "arm64" }.should be_false
  end

  it "says plainly when the agent is too old" do
    host = library_host
    host.features = Set{"os_profiles", "isos"}
    listing = Hotdish::VMs::HostImages.listing(host)
    listing.error.to_s.should contain("agent is too old")
    expect_raises(Hotdish::VMs::Error, /agent is too old/) { Hotdish::VMs::HostImages.fetch(host, Hotdish::VMs::Images.find_by_name?("debian-12").not_nil!, false, VMSpec.actor) }
    expect_raises(Hotdish::VMs::Error, /agent is too old/) { Hotdish::VMs::HostImages.delete(host, "stray.img", VMSpec.actor) }
  end

  it "downloads as a job with the image subject and the full actor" do
    host = library_host
    actor = Hotdish::Audit::Actor.new("josh", "203.0.113.9", "laptop")
    image = Hotdish::VMs::HostImages.image_for(host, "rocky-9")
    job_id = Hotdish::VMs::HostImages.fetch(host, image, false, actor)
    VMSpec.wait_idle
    job = Hotdish::Jobs.find(job_id).not_nil!
    job.status.should eq("succeeded")
    job.kind.should eq("image.download")
    job.subject.type.should eq("image")
    job.subject.id.should eq(image.id)
    job.subject.label.should eq("Rocky Linux 9")
    job.source_ip.should eq("203.0.113.9")
    job.token_name.should eq("laptop")
    host.fetched.last.name.should eq("rocky-9")
    audits("image.download").should eq(1)
    audits("image.downloaded").should eq(1)
    Hotdish::VMs::HostImages.fetch(host, image, true, actor)
    VMSpec.wait_idle
    audits("image.refresh").should eq(1)
  end

  it "won't delete an image a VM was made from or boots for rescue, and says which" do
    host = library_host
    make("web01", "debian-12")
    make("db01", "rocky-9")
    host.image_files = [
      Hotdish::HostTypes::ImageFile.new("debian-12-genericcloud-amd64.qcow2", 400_i64, 10_i64),
      Hotdish::HostTypes::ImageFile.new("noble-server-cloudimg-amd64.img", 400_i64, 10_i64),
      Hotdish::HostTypes::ImageFile.new("stray.img", 5_i64, 30_i64),
    ]
    error = expect_raises(Hotdish::VMs::ImageInUseError) { Hotdish::VMs::HostImages.delete(host, "debian-12-genericcloud-amd64.qcow2", VMSpec.actor) }
    error.message.to_s.should eq("local still needs Debian 12 (bookworm): web01 was made from it and needs it to reinstall")
    error = expect_raises(Hotdish::VMs::ImageInUseError) { Hotdish::VMs::HostImages.delete(host, "noble-server-cloudimg-amd64.img", VMSpec.actor) }
    error.message.to_s.should eq("local still needs Ubuntu 24.04 LTS: db01 and web01 boot it for rescue mode")
    Hotdish::VMs::HostImages.delete(host, "stray.img", VMSpec.actor)
    host.deleted_images.should eq(["stray.img"])
    audits("image.delete").should eq(1)
    audits("image.delete", "failed").should eq(2)
  end
end

describe "weekly image refresh with systems turned off" do
  it "keeps refreshing a turned-off system that VMs still use and skips custom images" do
    host = library_host
    make("web01", "debian-12")
    Hotdish::VMs::Systems.set_enabled("debian-12", false, VMSpec.actor)
    Hotdish::VMs::CustomImages.add(custom_input, VMSpec.actor)
    make("web02", "custom-golden-web")
    host.calls.clear
    Hotdish::VMs::ImageRefresher.refresh_all(VMSpec.actor)
    VMSpec.wait_idle
    host.calls.select(&.starts_with?("refresh_image")).sort.should eq(["refresh_image debian-12", "refresh_image ubuntu-24.04"])
    audits("image.downloaded").should eq(2)
    Hotdish::VMs::CachedImages.for_host(host.id).not_nil!.should contain("debian-12")
  end
end

describe Hotdish::VMs::CachedImages do
  it "records which systems a host has downloaded, and leaves the record alone when the host can't list" do
    host = library_host
    host.image_files = [Hotdish::HostTypes::ImageFile.new("debian-12-genericcloud-amd64.qcow2", 400_i64, 10_i64)]
    Hotdish::VMs::CachedImages.for_host(host.id).should be_nil
    Hotdish::VMs::CachedImages.refresh(host).should eq(["debian-12"])
    Hotdish::VMs::CachedImages.all.should eq({host.id => ["debian-12"]})
    host.features = Set{"os_profiles", "isos"}
    Hotdish::VMs::CachedImages.refresh(host).should be_nil
    Hotdish::VMs::CachedImages.for_host(host.id).should eq(["debian-12"])
  end

  it "notes a system as soon as a download finishes or a VM is made from it" do
    host = library_host
    Hotdish::VMs::CachedImages.store(host.id, [] of String)
    Hotdish::VMs::HostImages.fetch(host, Hotdish::VMs::HostImages.image_for(host, "rocky-9"), false, VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::CachedImages.for_host(host.id).should eq(["rocky-9"])
    make("web01", "debian-12")
    Hotdish::VMs::CachedImages.for_host(host.id).should eq(["debian-12", "rocky-9"])
  end
end
