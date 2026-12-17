require "../spec_helper"
require "../../src/hotdish/mac_address"

describe Hotdish::MacAddress do
  it "generates a lower-case QEMU address" do
    Hotdish::MacAddress.random.should match(/\A52:54:00(:[a-f0-9]{2}){3}\z/)
  end

  it "checks the caller's transaction when choosing an address" do
    mac = "52:54:00:aa:bb:cc"
    Hotdish.db.transaction do |conn|
      Hotdish::MacAddress.taken?(conn, mac).should be_false
      conn.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, 'guest', ?, 1, 1, 1024, 10)", mac.upcase)
      Hotdish::MacAddress.taken?(conn, mac).should be_true
    end
    Hotdish::MacAddress.taken?(Hotdish.db.reader, mac).should be_true
  end
end
