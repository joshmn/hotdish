require "../spec_helper"
require "../../src/hotdish/backups/disk"

describe Hotdish::Backups::Disk do
  it "reads available space from linux df -Pk output" do
    output = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/vda1        103081248  21312512  76468256      22% /var/lib/hotdish\n"
    Hotdish::Backups::Disk.parse_free(output).should eq(76468256_i64 * 1024)
  end

  it "reads macos df -Pk output" do
    output = "Filesystem    1024-blocks      Used Available Capacity  Mounted on\n/dev/disk3s5    971350180 389418380 546812124    42%    /System/Volumes/Data\n"
    Hotdish::Backups::Disk.parse_free(output).should eq(546812124_i64 * 1024)
  end

  it "copes with a mount point that has spaces and a wrapped device name" do
    output = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/mapper/very-long-name 1000 400 600 40% /mnt/my disk\n"
    Hotdish::Backups::Disk.parse_free(output).should eq(600_i64 * 1024)
  end

  it "raises on output it can't read" do
    expect_raises(Hotdish::Backups::Error, /couldn't read free space/) { Hotdish::Backups::Disk.parse_free("", "/x") }
    expect_raises(Hotdish::Backups::Error) { Hotdish::Backups::Disk.parse_free("Filesystem\nnonsense here\n") }
  end
end
