require "../spec_helper"

private def add_vm(name : String) : Int64
  Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, ?, ?, 1, 2, 2048, 20, 'ready')", name, "52:54:00:00:00:#{name[-2..]}").last_insert_id
end

describe "Hotdish::Jobs subjects and who started them" do
  it "stores the subject it is given" do
    subject = Hotdish::Jobs::Subject.private_network(5_i64, "backend")
    id = Hotdish::Jobs.enqueue("private_network.delete", host_id: 1_i64, actor: "josh", subject: subject) { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    job = Hotdish::Jobs.find(id).not_nil!
    job.subject_type.should eq("private_network")
    job.subject_id.should eq(5)
    job.subject_label.should eq("backend")
    job.subject.should eq(subject)
  end

  it "derives a vm subject from vm_id and looks up the name when it isn't passed" do
    vm_id = add_vm("web01")
    id = Hotdish::Jobs.enqueue("vm.restart", host_id: 1_i64, actor: "josh", vm_id: vm_id) { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Jobs.find(id).not_nil!.subject.should eq(Hotdish::Jobs::Subject.vm(vm_id, "web01"))
  end

  it "derives a host subject with the host name when there is no vm" do
    id = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: "josh") { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Jobs.find(id).not_nil!.subject.should eq(Hotdish::Jobs::Subject.new("host", 1_i64, "local"))
    Hotdish::Jobs::Subject.derive(1_i64, nil, "gone01").should eq(Hotdish::Jobs::Subject.new("vm", nil, "gone01"))
    Hotdish::Jobs::Subject.derive(9_i64, nil, nil).label.should eq("host 9")
  end

  it "records the source ip and token name of the actor" do
    actor = Hotdish::Audit::Actor.new("josh", "203.0.113.9", "deploy-bot")
    id = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: actor) { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    job = Hotdish::Jobs.find(id).not_nil!
    job.actor.should eq("josh")
    job.source_ip.should eq("203.0.113.9")
    job.token_name.should eq("deploy-bot")
    job.audit_actor.should eq(actor)
  end

  it "still takes a bare actor name" do
    id = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: "system") { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    job = Hotdish::Jobs.find(id).not_nil!
    job.audit_actor.should eq(Hotdish::Audit::Actor.new("system"))
    job.source_ip.should be_nil
  end

  it "falls back to vm or host for rows written without a subject" do
    vm_id = add_vm("web02")
    with_vm = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, actor) VALUES (1, ?, 'web02', 'backup', 'agent:local')", vm_id).last_insert_id
    bare = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor) VALUES (1, 'db_backup', 'system')").last_insert_id
    Hotdish::Jobs.find(with_vm).not_nil!.subject.should eq(Hotdish::Jobs::Subject.vm(vm_id, "web02"))
    Hotdish::Jobs.find(bare).not_nil!.subject.type.should eq("host")
  end

  it "puts the subject, ip and token in the job json" do
    actor = Hotdish::Audit::Actor.new("josh", "198.51.100.4", nil)
    id = Hotdish::Jobs.enqueue("image.refresh", host_id: 1_i64, actor: actor, subject: Hotdish::Jobs::Subject.image(1_i64, "ubuntu-24.04")) { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    json = JSON.parse(Hotdish::Jobs.find(id).not_nil!.to_json)
    json["subject"].should eq(JSON.parse(%({"type":"image","id":1,"label":"ubuntu-24.04"})))
    json["source_ip"].should eq("198.51.100.4")
    json["token_name"].raw.should be_nil
    json["status"].should eq("succeeded")
  end

  it "lists jobs by subject and filters" do
    vm_id = add_vm("web03")
    network = Hotdish::Jobs::Subject.private_network(3_i64, "lan")
    a = Hotdish::Jobs.enqueue("private_network.join", host_id: 1_i64, actor: "josh", vm_id: vm_id, vm_name: "web03", subject: network) { |_| }
    b = Hotdish::Jobs.enqueue("vm.restart", host_id: 1_i64, actor: "josh", vm_id: vm_id, vm_name: "web03") { |_| }
    c = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: "josh") { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Jobs.for_subject("private_network", 3_i64).map(&.id).should eq([a])
    Hotdish::Jobs.for_subject("vm", vm_id).map(&.id).should eq([b])
    Hotdish::Jobs.for_vm(vm_id).map(&.id).should eq([b, a])
    Hotdish::Jobs.list(10, subject_type: "host").map(&.id).should eq([c])
    Hotdish::Jobs.list(10, subject_type: "vm", subject_id: vm_id).map(&.id).should eq([b])
    Hotdish::Jobs.list(10, vm_name: "web03").map(&.id).should eq([b, a])
  end

  it "drops the subject id when the thing is deleted but keeps the label" do
    vm_id = add_vm("web04")
    id = Hotdish::Jobs.enqueue("vm.restart", host_id: 1_i64, actor: "josh", vm_id: vm_id, vm_name: "web04") { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
    job = Hotdish::Jobs.find(id).not_nil!
    job.subject_id.should be_nil
    job.subject_label.should eq("web04")
    Hotdish::Jobs.for_subject("vm", vm_id).should be_empty
    fresh = add_vm("web05")
    Hotdish::Jobs.for_subject("vm", fresh).should be_empty
  end

  it "moves a job to a new subject" do
    id = Hotdish::Jobs.enqueue("backup", host_id: 1_i64, actor: "agent:local") { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Jobs.set_subject(id, Hotdish::Jobs::Subject.backup(8_i64, "web01", 1_764_558_245_i64))
    job = Hotdish::Jobs.find(id).not_nil!
    job.subject.should eq(Hotdish::Jobs::Subject.new("backup", 8_i64, "web01 backup 20251201T030405Z"))
    Hotdish::Jobs::Subject.backup(9_i64, "_hotdish", 1_764_558_245_i64).label.should eq("panel database backup 20251201T030405Z")
  end
end

describe "the job subject migration" do
  it "backfills subjects from vm, host, backup and private network rows" do
    Hotdish.db.close
    db = Hotdish::Database.new(File.join(SpecSupport.tmpdir, "old.db"))
    Hotdish.db = db
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS.select { |migration| migration.version < 78 })
    vm_id = add_vm("web01")
    gone = db.writer.exec("INSERT INTO jobs (host_id, vm_name, kind, actor) VALUES (1, 'old01', 'vm.delete', 'josh')").last_insert_id
    on_vm = db.writer.exec("INSERT INTO jobs (host_id, vm_id, kind, actor) VALUES (1, ?, 'vm.restart', 'josh')", vm_id).last_insert_id
    on_host = db.writer.exec("INSERT INTO jobs (host_id, kind, actor) VALUES (1, 'host.upgrade', 'josh')").last_insert_id
    backup_id = db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, started_at) VALUES (1, ?, 'web01', 'manual', 'p/', 'succeeded', 1764558245)", vm_id).last_insert_id
    restore = db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, params, actor) VALUES (1, ?, 'web01', 'restore', ?, 'josh')", vm_id, {"backup_id" => backup_id.to_s}.to_json).last_insert_id
    missing_backup = db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, params, actor) VALUES (1, ?, 'web01', 'backup', ?, 'josh')", vm_id, {"backup_id" => "999"}.to_json).last_insert_id
    network_id = db.writer.exec("INSERT INTO private_networks (host_id, name, cidr) VALUES (1, 'lan', '10.9.0.0/24')").last_insert_id
    joined = db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, params, actor) VALUES (1, ?, 'web01', 'private_network.join', ?, 'josh')", vm_id, {"network" => "lan", "network_id" => network_id.to_s}.to_json).last_insert_id
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    row = ->(id : Int64) { db.reader.query_one("SELECT subject_type, subject_id, subject_label FROM jobs WHERE id = ?", id, as: {String, Int64?, String}) }
    row.call(gone).should eq({"vm", nil, "old01"})
    row.call(on_vm).should eq({"vm", vm_id, "web01"})
    row.call(on_host).should eq({"host", 1_i64, "local"})
    row.call(restore).should eq({"backup", backup_id, "web01 backup 20251201T030405Z"})
    row.call(missing_backup).should eq({"vm", vm_id, "web01"})
    row.call(joined).should eq({"private_network", network_id, "lan"})
    db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE subject_type IS NULL", as: Int64).should eq(0)
    db.reader.query_one("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'jobs_subject'", as: Int64).should eq(1)
  end
end
