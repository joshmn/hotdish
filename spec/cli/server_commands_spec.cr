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
