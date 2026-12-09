require "../spec_helper"
require "../../src/hotdish/vms/guest_scripts/network_migration"

private def migrate_network(script : String, directory : String, filename : String? = nil) : Process::Status
  arguments = ["-c", script, "hotdish", directory]
  arguments << filename if filename
  Process.run("/bin/sh", arguments, output: Process::Redirect::Close, error: Process::Redirect::Close)
end

describe Hotdish::VMs::GuestScripts::NetworkMigration do
  it "preserves original bytes for rollback and treats network paths as positional arguments" do
    directory = File.join(SpecSupport.tmpdir, "network's original files")
    Dir.mkdir_p(directory)
    current = "network:\n  version: 2\n"
    old = "[connection]\nid=old\n"
    File.write(File.join(directory, "90-hotdish.yaml"), current)
    File.write(File.join(directory, "old connection"), old)
    Dir.mkdir(File.join(directory, "nested"))
    File.write(File.join(directory, "nested", "keep"), "nested\n")
    migrate_network(Hotdish::VMs::GuestScripts::NetworkMigration::BACKUP, directory, "90-hotdish.yaml").success?.should be_true
    File.read(File.join(directory, "90-hotdish.yaml")).should eq(current)
    File.exists?(File.join(directory, "old connection")).should be_false
    File.read(File.join(directory, "nested", "keep")).should eq("nested\n")
    File.write(File.join(directory, "90-hotdish.yaml"), "replacement\n")
    migrate_network(Hotdish::VMs::GuestScripts::NetworkMigration::RESTORE, directory).success?.should be_true
    File.read(File.join(directory, "90-hotdish.yaml")).should eq(current)
    File.read(File.join(directory, "old connection")).should eq(old)
  end
end
