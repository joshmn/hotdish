require "./remote_helper"

describe Hotdish::Remote::Export do
  before_each do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Dir.mkdir_p(Hotdish::Paths.etc)
    Dir.mkdir_p(Hotdish::Paths.keys)
    Dir.mkdir_p(Hotdish::Paths.recordings)
    File.write(Hotdish::Paths.secret_key, "ab" * 32 + "\n", perm: 0o600)
    File.write(Hotdish::Paths.config_file, "role: controller\n")
    File.write(File.join(Hotdish::Paths.keys, "backup.age.key"), "AGE-SECRET-KEY-1TEST", perm: 0o600)
    File.write(File.join(Hotdish::Paths.keys, "ca.key"), "ca key", perm: 0o600)
    File.write(File.join(Hotdish::Paths.recordings, "1.cast"), "{\"version\":2}\n")
    Hotdish::Settings.set("vm.username", "exported")
  end

  it "bundles the snapshot, keys, recordings and config and imports them elsewhere" do
    bundle = File.join(SpecSupport.tmpdir, "hotdish.tar.age")
    manifest = Hotdish::Remote::Export.write(bundle, "correct horse")
    manifest.files.should contain("controller/hotdish.db")
    manifest.files.should contain("controller/keys/backup.age.key")
    manifest.files.should contain("controller/keys/ca.key")
    manifest.files.should contain("controller/recordings/1.cast")
    manifest.files.should contain("etc/secret.key")
    manifest.files.should contain("etc/config.yml")
    File.read(bundle).should_not contain("AGE-SECRET-KEY")

    destination = SpecSupport.tmpdir
    imported = Hotdish::Remote::Export.import(bundle, "correct horse", destination)
    imported.version.should eq(Hotdish::VERSION)
    File.read(File.join(destination, "controller/keys/backup.age.key")).should eq("AGE-SECRET-KEY-1TEST")
    File.read(File.join(destination, "etc/secret.key")).should eq("ab" * 32 + "\n")
    File.read(File.join(destination, "controller/recordings/1.cast")).should eq("{\"version\":2}\n")
    (File.info(File.join(destination, "controller/keys/ca.key")).permissions.value & 0o077).should eq(0)
    restored = Hotdish::Database.new(File.join(destination, "controller/hotdish.db"))
    restored.reader.query_one("SELECT value FROM settings WHERE key = 'vm.username'", as: String).should eq("exported")
    restored.close
  end

  it "refuses the wrong passphrase and files that are not exports" do
    bundle = File.join(SpecSupport.tmpdir, "hotdish.tar.age")
    Hotdish::Remote::Export.write(bundle, "right")
    expect_raises(Hotdish::Remote::Export::Error, /passphrase/) { Hotdish::Remote::Export.import(bundle, "wrong", SpecSupport.tmpdir) }
    junk = File.join(SpecSupport.tmpdir, "junk")
    File.write(junk, "not an export at all, just some text that is long enough to pass the size check............")
    expect_raises(Hotdish::Remote::Export::Error) { Hotdish::Remote::Export.import(junk, "right", SpecSupport.tmpdir) }
    expect_raises(Hotdish::Remote::Export::Error) { Hotdish::Remote::Export.write(File.join(SpecSupport.tmpdir, "x"), "") }
  end

  it "refuses an export that smuggles a symlink" do
    work = SpecSupport.tmpdir
    stage = File.join(work, "stage")
    Dir.mkdir_p(stage)
    File.write(File.join(stage, "manifest.json"), %({"version":"0","created_at":0,"files":[]}))
    File.symlink("/etc/passwd", File.join(stage, "evil"))
    tarball = File.join(work, "evil.tar")
    Hotdish::Shell.run!("tar", ["-cf", tarball, "-C", stage, "."])
    bundle = File.join(work, "evil.tar.age")
    File.write(bundle, Hotdish::Kit.seal(File.read(tarball).to_slice, "pw"))
    destination = SpecSupport.tmpdir
    expect_raises(Hotdish::Remote::Export::Error, /link/) { Hotdish::Remote::Export.import(bundle, "pw", destination) }
    Dir.children(destination).should be_empty
  end
end
