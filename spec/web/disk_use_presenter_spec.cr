require "../spec_helper"
require "../../src/hotdish/web/presenters/disk_use_presenter"

private def guest(filesystems : Array(Hotdish::HostTypes::GuestFilesystem)?) : Hotdish::Monitoring::Store::GuestDisks
  Hotdish::Monitoring::Store::GuestDisks.new(filesystems, 0_i64)
end

describe Hotdish::Web::Presenters::DiskUsePresenter do
  it "says why there's nothing to show" do
    presenter = Hotdish::Web::Presenters::DiskUsePresenter
    presenter.note(nil, false, nil).should eq("Hot Dish reads this from inside the VM while it's running.")
    presenter.note(nil, true, nil).should eq("Not read yet. Hot Dish asks the guest agent once a minute.")
    presenter.note(nil, true, Hotdish::Monitoring::Store::AgentState.new(false, 0_i64)).should eq("The guest agent isn't answering, so Hot Dish can't see inside the VM.")
    presenter.note(guest(nil), true, nil).not_nil!.should contain("doesn't report filesystem sizes")
    presenter.note(guest([] of Hotdish::HostTypes::GuestFilesystem), true, nil).should eq("The guest agent didn't report any filesystems.")
    presenter.note(guest([Hotdish::HostTypes::GuestFilesystem.new("/", "ext4", 10_i64, 5_i64)]), true, nil).should be_nil
  end

  it "finds the host filesystem that holds the vm disks" do
    disks = [
      Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 50_i64),
      Hotdish::HostTypes::DiskUsage.new("/var/lib", "/dev/sdb1", 100_i64, 10_i64),
      Hotdish::HostTypes::DiskUsage.new("/var/lib/other", "/dev/sdc1", 100_i64, 10_i64),
    ]
    Hotdish::Web::Presenters::DiskUsePresenter.holding(disks, "/var/lib/hotdish/host/disks").not_nil!.mount.should eq("/var/lib")
    Hotdish::Web::Presenters::DiskUsePresenter.holding(disks[0, 1], "/srv/disks").not_nil!.mount.should eq("/")
  end
end
