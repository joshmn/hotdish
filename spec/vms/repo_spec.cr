require "./support/all"

describe Hotdish::VMs::Repo do
  it "finds VMs by id, name and host and serializes them" do
    host = VMSpec.setup
    VMSpec.seed_pool
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.all.map(&.name).should eq(["web01"])
    Hotdish::VMs::Repo.for_host(1_i64).size.should eq(1)
    Hotdish::VMs::Repo.for_host(2_i64).should be_empty
    Hotdish::VMs::Repo.find?(vm.id).not_nil!.name.should eq("web01")
    Hotdish::VMs::Repo.find_by_name?("nope").should be_nil
    expect_raises(Hotdish::VMs::NotFoundError) { Hotdish::VMs::Repo.find_by_name!("nope") }
    json = JSON.parse(Hotdish::VMs::Repo.find_by_name!("web01").to_json)
    json["protected"].as_bool.should be_true
    json["ip_address"].as_s.should eq("10.0.0.2")
    json["status"].as_s.should eq("ready")
  end

  it "keeps names unique at the database level" do
    VMSpec.setup
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, 'a', '52:54:00:00:00:01', 1, 1, 512, 5)")
    expect_raises(SQLite3::Exception) do
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'two', 'remote')")
      Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (2, 'a', '52:54:00:00:00:02', 1, 1, 512, 5)")
    end
  end

  it "runs the periodic tasks" do
    host = VMSpec.setup
    VMSpec.seed_pool
    host.add_domain("mystery")
    Hotdish::VMs::Drift.start
    Hotdish::VMs::ImageRefresher.start
    sleep 100.milliseconds
    Hotdish::Runtime.stop!
    Hotdish::Monitoring::Alerts.calls.any? { |call| call.kind == "fire" && call.rule_key == "host_drift" }.should be_true
    sleep 50.milliseconds
    Hotdish::Runtime.reset!
    VMSpec.wait_idle
  end
end
