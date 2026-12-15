require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Auth::RecoveryCodes.cost = 4

describe "hotdish admin reset-2fa" do
  it "turns two factor off, drops recovery codes and sessions, and records it" do
    id = Hotdish::Auth.create_user("josh", "correct horse battery")
    _, session_id = Hotdish::Auth::Sessions.create(id)
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, Hotdish::Auth::TOTP.code_at(secret), Time.utc).should be_true
    Hotdish::Auth::RecoveryCodes.generate(id)

    code, output = CLISupport.capture { Hotdish::CLI::ServerCommands.reset_two_factor("JOSH", Hotdish::Audit::Actor.new("cli")) }

    code.should eq(0)
    output.should contain("reset two factor for josh")
    Hotdish::Auth::TwoFactor.enabled?(id).should be_false
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(0)
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
    Hotdish.db.reader.query_one("SELECT actor || ' ' || target FROM audit_log WHERE action = 'user.totp_reset'", as: String).should eq("cli josh")
  end

  it "fails for a user that doesn't exist" do
    expect_raises(Hotdish::CLI::Failure, /no user named nobody/) do
      Hotdish::CLI::ServerCommands.reset_two_factor("nobody", Hotdish::Audit::Actor.new("cli"))
    end
  end
end

private class BackupKeyRunner < SpecSupport::FakeRunner
  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    if command == "age-keygen" && args.first? == "-o"
      File.write(args[1], "# created: 2026-12-06T00:00:00Z\n# public key: age1newkey\nAGE-SECRET-KEY-1NEW\n", perm: 0o600)
      return Hotdish::Shell::Result.new(command, args, "", "", 0, 0.seconds)
    end
    super
  end
end

describe "hotdish admin reset-backup-key" do
  it "makes a new key, keeps the old one, reopens the download, forces full copies and records it" do
    Hotdish::Paths.root = SpecSupport.tmpdir
    Hotdish::Shell.runner = BackupKeyRunner.new
    Dir.mkdir_p(Hotdish::Paths.keys)
    File.write(Hotdish::Keys.age_identity_path, "# public key: age1oldkey\nAGE-SECRET-KEY-1OLD\n", perm: 0o600)
    Hotdish::Settings.set("backup.age_key_confirmed", "true")
    vm_id = Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'web01', '52:54:00:00:00:01', 1, 2, 2048, 20, 'ready')").last_insert_id

    code, output = CLISupport.capture { Hotdish::CLI::ServerCommands.reset_backup_key(true, Hotdish::Audit::Actor.new("cli")) }

    code.should eq(0)
    output.should contain("its public key is age1newkey")
    output.should contain("the next backup of 1 vm will be a full copy")
    Hotdish::Keys.age_recipient.should eq("age1newkey")
    retired = Dir.children(Hotdish::Paths.keys).find(&.includes?("retired")).not_nil!
    File.read(File.join(Hotdish::Paths.keys, retired)).should contain("AGE-SECRET-KEY-1OLD")
    output.should contain(retired)
    Hotdish::Settings.bool("backup.age_key_confirmed").should be_false
    Hotdish::Backups::Chain.reset_at(vm_id).not_nil![1].should eq("the backup key was reset")
    Hotdish.db.reader.query_one("SELECT actor || ' ' || target FROM audit_log WHERE action = 'backup.key_reset'", as: String).should eq("cli backup-key")
  end
end

describe "hotdish setting set" do
  it "refuses a name it doesn't know and suggests the one that was meant" do
    expect_raises(Hotdish::CLI::Failure, "there's no setting called vm.vcpu, did you mean vm.vcpus?") do
      Hotdish::CLI::ServerCommands.setting(Hotdish::CLI::Args::Setting.new("vm.vcpu", "4"))
    end
    Hotdish::Settings.stored?("vm.vcpu").should be_false
  end

  it "knows settings that have no default and secrets" do
    {"vm.vcpus", "agent.public_url", "agent.tls_names", "smtp.password"}.each { |key| Hotdish::Settings.known?(key).should be_true }
    Hotdish::Settings.known?("panel.moved_to").should be_false
  end
end

describe "restoring over an existing panel" do
  it "removes the old database together with its wal files" do
    Hotdish::Paths.root = SpecSupport.tmpdir
    Dir.mkdir_p(File.dirname(Hotdish::Paths.database))
    files = ["", "-wal", "-shm"].map { |suffix| Hotdish::Paths.database + suffix }
    files.each { |path| File.write(path, "x") }
    Hotdish::CLI::Importer.remove_database
    files.none? { |path| File.exists?(path) }.should be_true
  end
end

describe "import --from-s3 target" do
  it "falls back to us-east-1 when the region is blank, like the panel" do
    keys = {"HOTDISH_S3_ENDPOINT" => "", "HOTDISH_S3_REGION" => "", "HOTDISH_S3_BUCKET" => "b", "HOTDISH_S3_PREFIX" => "", "HOTDISH_S3_ACCESS_KEY" => "a", "HOTDISH_S3_SECRET_KEY" => "s"}
    begin
      keys.each { |name, value| ENV[name] = value }
      Hotdish::CLI::Importer.s3_target.region.should eq("us-east-1")
      ENV["HOTDISH_S3_REGION"] = "  eu-west-2 "
      Hotdish::CLI::Importer.s3_target.region.should eq("eu-west-2")
    ensure
      keys.each_key { |name| ENV.delete(name) }
    end
  end
end

describe "export passphrase" do
  it "comes from HOTDISH_PASSPHRASE when it is set, like import" do
    options = Hotdish::CLI::Args::Export.new("kit.tar.age", false)
    begin
      ENV["HOTDISH_PASSPHRASE"] = "correct horse"
      Hotdish::CLI::ServerCommands.export_passphrase(options).should eq("correct horse")
    ensure
      ENV.delete("HOTDISH_PASSPHRASE")
    end
  end
end
