require "./support/all"

class KeygenRunner < SpecSupport::FakeRunner
  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    result = super
    case command
    when "ssh-keygen"
      if file = args[(args.index("-f") || -2) + 1]?
        if args.includes?("-t")
          File.write(file, "-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n-----END OPENSSH PRIVATE KEY-----\n", perm: 0o600)
          File.write(file + ".pub", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIfake hotdish\n", perm: 0o644)
          return Hotdish::Shell::Result.new(command, args, "", "", 0, 0.seconds)
        end
      end
    when "age-keygen"
      if args.first? == "-o"
        File.write(args[1], "# created: 2026-12-01T00:00:00Z\n# public key: age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq\nAGE-SECRET-KEY-1FAKEFAKEFAKE\n", perm: 0o600)
        return Hotdish::Shell::Result.new(command, args, "", "", 0, 0.seconds)
      end
    end
    result
  end
end

private def with_paths : Nil
  root = SpecSupport.tmpdir
  Hotdish::Paths.root = root
  Hotdish::Paths.etc = File.join(root, "etc")
end

describe Hotdish::Kit do
  it "round trips" do
    data = Random::Secure.random_bytes(5000)
    sealed = Hotdish::Kit.seal(data, "correct horse")
    String.new(sealed[0, 6]).should eq("HDKIT1")
    sealed.size.should be > data.size
    Hotdish::Kit.open(sealed, "correct horse").should eq(data)
  end

  it "round trips empty data and gives different output each time" do
    first = Hotdish::Kit.seal(Bytes.empty, "pw")
    second = Hotdish::Kit.seal(Bytes.empty, "pw")
    first.should_not eq(second)
    Hotdish::Kit.open(first, "pw").size.should eq(0)
  end

  it "rejects the wrong passphrase" do
    sealed = Hotdish::Kit.seal("secret".to_slice, "right")
    expect_raises(Hotdish::Kit::WrongPassphrase) { Hotdish::Kit.open(sealed, "wrong") }
  end

  it "rejects tampering, truncation and other formats" do
    sealed = Hotdish::Kit.seal("secret".to_slice, "pw")
    tampered = sealed.dup
    tampered[30] = tampered[30] ^ 0xff_u8
    expect_raises(Hotdish::Kit::WrongPassphrase) { Hotdish::Kit.open(tampered, "pw") }
    expect_raises(Hotdish::Kit::Error) { Hotdish::Kit.open(sealed[0, 20], "pw") }
    expect_raises(Hotdish::Kit::Error, /isn't a Hot Dish recovery kit/) { Hotdish::Kit.open(Random::Secure.random_bytes(100), "pw") }
  end

  it "refuses an empty passphrase" do
    expect_raises(Hotdish::Kit::Error) { Hotdish::Kit.seal("x".to_slice, "") }
  end
end

describe Hotdish::Keys do
  it "creates the secret key, ssh keypair and age key once" do
    with_paths
    runner = KeygenRunner.new
    Hotdish::Shell.runner = runner
    Hotdish::Keys.ensure!
    File.exists?(Hotdish::Paths.secret_key).should be_true
    File.info(Hotdish::Paths.secret_key).permissions.value.should eq(0o600)
    File.info(Hotdish::Keys.ssh_private_key_path).permissions.value.should eq(0o600)
    File.info(Hotdish::Keys.age_identity_path).permissions.value.should eq(0o600)
    Hotdish::Keys.ssh_public_key.should start_with("ssh-ed25519 ")
    Hotdish::Keys.age_recipient.should start_with("age1")
    Hotdish::Keys.age_identity.should contain("AGE-SECRET-KEY")
    runner.ran?("ssh-keygen", "-t", "ed25519", "-N", "", "-C", "hotdish", "-f", Hotdish::Keys.ssh_private_key_path).should be_true
    runner.ran?("age-keygen", "-o", Hotdish::Keys.age_identity_path).should be_true
    count = runner.calls.size
    Hotdish::Keys.ensure!
    runner.calls.size.should eq(count)
  end

  it "regenerates only the public key when the private key exists" do
    with_paths
    runner = KeygenRunner.new
    Hotdish::Shell.runner = runner
    Hotdish::Keys.ensure!
    private_before = File.read(Hotdish::Keys.ssh_private_key_path)
    File.delete(Hotdish::Keys.ssh_public_key_path)
    runner.on("ssh-keygen", ["-y", "-f", Hotdish::Keys.ssh_private_key_path], stdout: "ssh-ed25519 AAAArestored\n")
    Hotdish::Keys.ensure!
    Hotdish::Keys.ssh_public_key.should eq("ssh-ed25519 AAAArestored")
    File.read(Hotdish::Keys.ssh_private_key_path).should eq(private_before)
    runner.calls.count { |call| call.command == "ssh-keygen" && call.args.includes?("-t") }.should eq(1)
  end

  it "generates a fresh pair when the private key is missing" do
    with_paths
    runner = KeygenRunner.new
    Hotdish::Shell.runner = runner
    Hotdish::Keys.ensure!
    File.delete(Hotdish::Keys.ssh_private_key_path)
    Hotdish::Keys.ensure!
    File.exists?(Hotdish::Keys.ssh_private_key_path).should be_true
    runner.calls.count { |call| call.command == "ssh-keygen" && call.args.includes?("-t") }.should eq(2)
  end

  it "builds a recovery kit that opens with the passphrase" do
    with_paths
    Hotdish::Shell.runner = KeygenRunner.new
    Hotdish::Keys.ensure!
    kit = Hotdish::Keys.recovery_kit("pass phrase")
    payload = JSON.parse(String.new(Hotdish::Kit.open(kit, "pass phrase")))
    payload["secret_key"].as_s.size.should eq(64)
    payload["age_identity"].as_s.should contain("AGE-SECRET-KEY")
    payload["ssh_private_key"].as_s.should contain("PRIVATE KEY")
    payload["ssh_public_key"].as_s.should start_with("ssh-ed25519")
    expect_raises(Hotdish::Kit::WrongPassphrase) { Hotdish::Kit.open(kit, "nope") }
  end

  it "moves the backup key aside and makes a new one" do
    with_paths
    Hotdish::Shell.runner = KeygenRunner.new
    Hotdish::Keys.ensure!
    File.write(Hotdish::Keys.age_identity_path, "OLD KEY\n", perm: 0o600)
    first = Hotdish::Keys.reset_age_key.not_nil!
    second = Hotdish::Keys.reset_age_key.not_nil!
    first.should_not eq(second)
    File.read(first).should eq("OLD KEY\n")
    File.info(first).permissions.value.should eq(0o600)
    File.read(second).should contain("AGE-SECRET-KEY")
    Hotdish::Keys.age_identity.should contain("AGE-SECRET-KEY")
    File.info(Hotdish::Keys.age_identity_path).permissions.value.should eq(0o600)
  end

  it "makes a backup key when there isn't one to move aside" do
    with_paths
    Hotdish::Shell.runner = KeygenRunner.new
    Hotdish::Keys.reset_age_key.should be_nil
    Hotdish::Keys.age_recipient.should start_with("age1")
  end

  it "puts the old backup key back when making the new one fails" do
    with_paths
    Hotdish::Shell.runner = KeygenRunner.new
    Hotdish::Keys.ensure!
    File.write(Hotdish::Keys.age_identity_path, "OLD KEY\n", perm: 0o600)
    Hotdish::Shell.runner = SpecSupport::FakeRunner.new
    expect_raises(Exception) { Hotdish::Keys.reset_age_key }
    File.read(Hotdish::Keys.age_identity_path).should eq("OLD KEY\n")
    Dir.children(Hotdish::Paths.keys).none?(&.includes?("retired")).should be_true
  end

  it "raises a clear error when keys are missing" do
    with_paths
    expect_raises(Hotdish::Keys::Error, /doesn't exist/) { Hotdish::Keys.ssh_public_key }
  end

  it "fails when ssh-keygen doesn't produce a key" do
    with_paths
    Hotdish::Shell.runner.as(SpecSupport::FakeRunner).on("ssh-keygen", stdout: "")
    expect_raises(Hotdish::Keys::Error, /didn't write/) { Hotdish::Keys.ensure! }
  end
end

describe Hotdish::SSHKeys do
  valid = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqetwdRsQSdUQ7CgrKHZxkY5vQS0cYQ7vYUJPnWvA josh@laptop"

  it "validates with ssh-keygen and stores the fingerprint" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    runner.on("ssh-keygen", ["-lf", "-"], stdout: "256 SHA256:abcDEF123 josh@laptop (ED25519)\n")
    key = Hotdish::SSHKeys.add("  laptop ", valid + "\n", VMSpec.actor)
    key.name.should eq("laptop")
    key.fingerprint.should eq("SHA256:abcDEF123")
    key.public_key.should eq(valid)
    runner.calls.last.input.not_nil!.strip.should eq(valid)
    Hotdish::SSHKeys.all.map(&.name).should eq(["laptop"])
    Hotdish::SSHKeys.find?(key.id).not_nil!.comment.should eq("josh@laptop")
    key.key_type.should eq("ssh-ed25519")
  end

  it "rejects duplicates by fingerprint" do
    Hotdish::Shell.runner.as(SpecSupport::FakeRunner).on("ssh-keygen", ["-lf", "-"], stdout: "256 SHA256:same x (ED25519)\n")
    Hotdish::SSHKeys.add("one", valid, VMSpec.actor)
    expect_raises(Hotdish::SSHKeys::DuplicateKey, /already added as one/) { Hotdish::SSHKeys.add("two", valid, VMSpec.actor) }
  end

  it "rejects garbage, private keys, multi line input and ssh-keygen failures" do
    runner = Hotdish::Shell.runner.as(SpecSupport::FakeRunner)
    expect_raises(Hotdish::SSHKeys::InvalidKey) { Hotdish::SSHKeys.add("x", "not a key", VMSpec.actor) }
    expect_raises(Hotdish::SSHKeys::InvalidKey, /private/) { Hotdish::SSHKeys.add("x", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----", VMSpec.actor) }
    expect_raises(Hotdish::SSHKeys::InvalidKey, /single line/) { Hotdish::SSHKeys.add("x", valid + "\n" + valid, VMSpec.actor) }
    expect_raises(Hotdish::SSHKeys::InvalidKey, /name/) { Hotdish::SSHKeys.add(" ", valid, VMSpec.actor) }
    runner.on("ssh-keygen", ["-lf", "-"], stderr: "(stdin) is not a public key file.", exit_code: 1)
    expect_raises(Hotdish::SSHKeys::InvalidKey, /not a public key file/) { Hotdish::SSHKeys.add("x", valid, VMSpec.actor) }
    Hotdish::SSHKeys.all.should be_empty
  end

  it "removes keys" do
    Hotdish::Shell.runner.as(SpecSupport::FakeRunner).on("ssh-keygen", ["-lf", "-"], stdout: "256 SHA256:zzz x (ED25519)\n")
    key = Hotdish::SSHKeys.add("one", valid, VMSpec.actor)
    Hotdish::SSHKeys.remove(key.id, VMSpec.actor)
    Hotdish::SSHKeys.all.should be_empty
    expect_raises(Hotdish::SSHKeys::NotFound) { Hotdish::SSHKeys.remove(key.id, VMSpec.actor) }
  end
end
