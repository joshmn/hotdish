require "../spec_helper"
require "../../src/hotdish/vms/repository"

describe Hotdish::VMs::Repository do
  it "rolls back a new VM with the rest of its reservations" do
    row = Hotdish::VMs::Repository::NewVM.new(
      host_id: 1_i64, name: "web01", mac: "52:54:00:12:34:56", image_id: 1_i64,
      vcpus: 2, ram_mb: 2048_i64, disk_gb: 20_i64, baseline: false, protected: true
    )
    Hotdish.db.writer.transaction do |transaction|
      conn = transaction.connection
      id = Hotdish::VMs::Repository.new(conn).insert(row)
      conn.query_one("SELECT status, desired_state, origin, network_managed, username, notes FROM vms WHERE id = ?", id,
        as: {String, String, String, Int64, String, String}).should eq({"provisioning", "running", "built", 1_i64, "", ""})
      raise DB::Rollback.new
    end
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE name = 'web01'", as: Int64).should eq 0
  end
end
