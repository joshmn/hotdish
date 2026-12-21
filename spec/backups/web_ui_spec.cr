require "./routes_spec"

module RouteSupport
  def self.flash(reply : Reply) : String
    cookie = (reply.headers.get?("Set-Cookie") || [] of String).find(&.starts_with?("hotdish_flash=")) || return ""
    URI.decode_www_form(cookie.lchop("hotdish_flash=").split(';').first)
  end

  def self.objects_for(fake : FakeS3, backup_id : Int64) : Array(String)
    prefix = Hotdish::Backups::Store.backup(backup_id).not_nil!.object_prefix
    fake.objects.keys.select(&.starts_with?(prefix))
  end
end

describe "html restore redirects" do
  it "sends an in place restore to its job log" do
    RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=web01")
    reply.status.should eq(302)
    reply.headers["Location"].should match(/\A\/jobs\/\d+\z/)
    BackupSpecSupport.wait_idle
  end

  it "sends a restore as new to the new vm, which shows the job log" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=Web01-Copy&return=/vms/web01/protect")
    reply.status.should eq(302)
    reply.headers["Location"].should eq("/vms/web01-copy")
    RouteSupport.flash(reply).should contain("a new VM named web01-copy")
    BackupSpecSupport.wait_idle
    host.restores.first.target_vm_name.should eq("web01-copy")
  end

  it "restores on the picked host with the picked address" do
    local = RouteSupport.setup
    rack = RouteSupport.rack
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web01-copy&host_id=#{rack.id}&address_mode=pick&address=192.168.#{rack.id}0.33&return=/vms/web01/protect")
    reply.headers["Location"].should eq("/vms/web01-copy")
    BackupSpecSupport.wait_idle
    local.restores.should be_empty
    rack.restores.first.network.not_nil!.address.should eq("192.168.#{rack.id}0.33")
    Hotdish::VMs::Repo.find_by_name?("web01-copy").not_nil!.host_id.should eq(rack.id)
  end

  it "takes the next free address when the picker says auto" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web01-copy&host_id=1&address_mode=auto&address=192.168.10.99")
    reply.headers["Location"].should eq("/vms/web01-copy")
    BackupSpecSupport.wait_idle
    host.restores.first.network.not_nil!.address.should eq("192.168.10.2")
  end

  it "asks for an address when pick is chosen without one" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web01-copy&host_id=1&address_mode=pick&return=/vms/web01/protect")
    reply.headers["Location"].should eq("/vms/web01/protect")
    RouteSupport.flash(reply).should contain("Choose an address, or let it use the next free one.")
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web01-copy&host_id=ghost&return=/vms/web01/protect")
    RouteSupport.flash(reply).should contain("No host named ghost.")
    host.restores.should be_empty
    Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
  end

  it "goes back to the vm's backups tab with a plain error" do
    host = RouteSupport.setup
    BackupSpecSupport.add_vm("web02")
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=new&name=web02&return=/vms/web01/protect")
    reply.headers["Location"].should eq("/vms/web01/protect")
    RouteSupport.flash(reply).should contain("A VM named web02 already exists.")
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=nope&return=https://evil.example/")
    reply.headers["Location"].should eq("/vms/web01/protect")
    host.restores.should be_empty
  end
end

describe "create backup from the web" do
  it "says what is missing instead of failing when s3 isn't set up" do
    host = RouteSupport.setup
    Hotdish::Settings.set("s3.bucket", "")
    BackupSpecSupport.add_vm("web01")
    reply = RouteSupport.call("POST", "/backups/vms/web01/backup", "return=/vms/web01/protect")
    reply.status.should eq(302)
    reply.headers["Location"].should eq("/vms/web01/protect")
    RouteSupport.flash(reply).should eq(%([["danger","Backups can't run: no backup destination is set up."]]))
    host.backups.should be_empty
  end

  it "says the backup key is missing" do
    host = RouteSupport.setup
    File.delete(Hotdish::Keys.age_identity_path)
    BackupSpecSupport.add_vm("web01")
    reply = RouteSupport.call("POST", "/backups/vms/web01/backup", "")
    reply.headers["Location"].should eq("/vms/web01/protect")
    RouteSupport.flash(reply).should contain("the backup key is missing")
    host.backups.should be_empty
  end

  it "starts a backup and returns where it was asked from" do
    host = RouteSupport.setup
    BackupSpecSupport.add_vm("web01")
    reply = RouteSupport.call("POST", "/backups/vms/web01/backup", "return=/backups")
    reply.headers["Location"].should eq("/backups")
    BackupSpecSupport.wait_idle
    host.backups.size.should eq(1)
  end
end

describe "backup manifest download" do
  it "serves the stored manifest as a file" do
    RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("GET", "/backups/#{backup_id}/manifest")
    reply.status.should eq(200)
    reply.headers["Content-Disposition"].should match(/\Aattachment; filename="web01-\d{8}T\d{6}Z-manifest.json"\z/)
    reply.json["sha256"].as_s.should eq("0" * 64)
  end

  it "is not found without a manifest" do
    RouteSupport.setup
    id = Hotdish::Backups::Store.insert_backup(1_i64, BackupSpecSupport.add_vm("web01"), "web01", "manual", "pending-x")
    RouteSupport.call("GET", "/backups/#{id}/manifest").status.should eq(404)
    RouteSupport.call("GET", "/backups/999/manifest").status.should eq(404)
  end
end

describe "backup delete" do
  it "removes the objects from s3 and hides the backup" do
    RouteSupport.setup
    fake = FakeS3.new
    BackupSpecSupport.configure_s3(fake.endpoint)
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = RouteSupport.good_backup(vm_id)
    prefix = Hotdish::Backups::Store.backup(backup_id).not_nil!.object_prefix
    fake.objects["#{prefix}disk.qcow2.zst.age"] = Bytes.new(10)
    fake.objects["#{prefix}manifest.json"] = "{}".to_slice
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/delete", "return=/vms/web01/protect")
    reply.status.should eq(302)
    reply.headers["Location"].should eq("/vms/web01/protect")
    BackupSpecSupport.wait_idle
    RouteSupport.objects_for(fake, backup_id).should be_empty
    Hotdish::Backups::Store.backup(backup_id).not_nil!.status.should eq("pruned")
    Hotdish::Backups::Service.list(vm_id).should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.delete'", as: Int64).should eq(1)
    fake.close
  end

  it "refuses while a restore is using the backup" do
    RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (1, 'restore', 'running', ?, 'josh')", {"backup_id" => backup_id.to_s}.to_json)
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/delete", "")
    RouteSupport.flash(reply).should contain("is using this backup")
    Hotdish::Backups::Store.backup(backup_id).not_nil!.status.should eq("succeeded")
  end

  it "refuses backups that didn't finish" do
    RouteSupport.setup
    id = Hotdish::Backups::Store.insert_backup(1_i64, BackupSpecSupport.add_vm("web01"), "web01", "manual", "pending-x")
    reply = RouteSupport.call("POST", "/backups/#{id}/delete", "")
    RouteSupport.flash(reply).should contain("Only successful backups can be deleted")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup_delete'", as: Int64).should eq(0)
  end
end

describe "backup return paths" do
  it "only goes back inside the panel" do
    Hotdish::Web::Forms::BackupSchedule.safe_return("/vms/web01/protect").should eq("/vms/web01/protect")
    Hotdish::Web::Forms::BackupSchedule.safe_return("/backups").should eq("/backups")
    Hotdish::Web::Forms::BackupSchedule.safe_return("//evil.example").should eq("/backups")
    Hotdish::Web::Forms::BackupSchedule.safe_return("https://evil.example/").should eq("/backups")
    Hotdish::Web::Forms::BackupSchedule.safe_return("/\\evil.example").should eq("/backups")
    Hotdish::Web::Forms::BackupSchedule.safe_return("/jobs/1", "/x").should eq("/x")
    Hotdish::Web::Forms::BackupSchedule.safe_return(nil, "/x").should eq("/x")
  end
end

describe "backups presenter" do
  it "suggests a restore name that isn't taken" do
    RouteSupport.setup
    BackupSpecSupport.add_vm("web01")
    Hotdish::Web::Presenters::BackupsPresenter.restore_name("web01").should eq("web01-restored")
    BackupSpecSupport.add_vm("web01-restored")
    Hotdish::Web::Presenters::BackupsPresenter.restore_name("web01").should eq("web01-restored-2")
    long = Hotdish::Web::Presenters::BackupsPresenter.restore_name("a" * 63)
    (long.size <= Hotdish::Web::Presenters::BackupsPresenter::NAME_LIMIT).should be_true
    Hotdish::Backups::Service.valid_name?(long).should be_true
  end

  it "keeps every suggestion within 63 characters, up to -restored-99" do
    RouteSupport.setup
    source = "w" + "x" * 62
    first = Hotdish::Web::Presenters::BackupsPresenter.restore_name(source)
    first.should eq("w" + "x" * 50 + "-restored")
    taken = [first] + (2..98).map { |number| "#{first}-#{number}" }
    taken.each_with_index do |name, index|
      Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (1, ?, ?, 1, 1, 512, 5)", name, "52:54:00:7e:00:#{index.to_s(16).rjust(2, '0')}")
    end
    last = Hotdish::Web::Presenters::BackupsPresenter.restore_name(source)
    last.should eq("#{first}-99")
    last.size.should eq(63)
    Hotdish::VMs::Names.valid?(last).should be_true
  end

  it "suggests a name that starts with a letter even for an old vm whose name doesn't" do
    RouteSupport.setup
    suggestion = Hotdish::Web::Presenters::BackupsPresenter.restore_name("9lives")
    suggestion.should eq("vm-9lives-restored")
    Hotdish::VMs::Names.valid?(suggestion).should be_true
  end

  it "restricts the restore name field the same way as the new vm form" do
    Hotdish::Web::Presenters::BackupsPresenter::NAME_LIMIT.should eq(63)
    form = File.read("src/views/backups/_restore_panel.ecr")
    form.should contain(%(pattern="[a-z][a-z0-9\\-]*"))
    File.read("src/views/vms/new.ecr").should contain(%(pattern="[a-z][a-z0-9\\-]*"))
  end

  it "lists a running scheduled backup with no row yet, then the stored ones" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    RouteSupport.good_backup(vm_id)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, phase, percent, params, actor) VALUES (1, ?, 'web01', 'backup', 'running', 'upload', 42.5, '{}', 'agent:local')", vm_id)
    items = Hotdish::Web::Presenters::BackupsPresenter.items(vm_id)
    items.size.should eq(2)
    items.first.running?.should be_true
    items.first.percent.should eq(42.5)
    items.first.how.should eq("Scheduled")
    items.last.restorable?.should be_true
    items.last.manifest?.should be_true
    items.last.how.should eq("Manual")
  end

  it "shows a finished backup as done while its job is still pruning" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    backup_id = RouteSupport.good_backup(vm_id)
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, phase, params, actor) VALUES (1, ?, 'web01', 'backup', 'running', 'prune', '{}', 'josh')", vm_id).last_insert_id
    Hotdish::Backups::Store.attach_job(backup_id, job_id)
    items = Hotdish::Web::Presenters::BackupsPresenter.items(vm_id)
    items.size.should eq(1)
    items.first.running?.should be_false
    items.first.status.should eq("succeeded")
  end

  it "reports what is missing" do
    RouteSupport.setup
    Hotdish::Web::Presenters::BackupsPresenter.readiness(1_i64).ready?.should be_true
    File.delete(Hotdish::Keys.age_identity_path)
    Hotdish::Settings.set("s3.bucket", "")
    missing = Hotdish::Web::Presenters::BackupsPresenter.readiness(1_i64)
    missing.s3.should be_false
    missing.key.should be_false
  end

  it "writes the schedule in plain words" do
    schedule = Hotdish::Backups::Schedule.new(1_i64, "weekly", 3, 1, 7, 4, 30)
    Hotdish::Web::Presenters::BackupsPresenter.retention_text(Hotdish::Backups::Schedule.new(1_i64, "daily", 3, 1, 1, 0, 0, nil, 1, 30)).should eq("Keeps the newest backup, plus the newest from each of the last 1 day and 1 month that have one. Anything older than 30 days is deleted, except the newest.")
    Hotdish::Web::Presenters::BackupsPresenter.size_text(Hotdish::Backups::Schedule.new(1_i64, "daily", 3, 1, 7, 4, 0, nil, 0, nil, 100), 5_i64 * Hotdish::Backups::GIB).should eq("Capped at 100 GB across all destinations. Using 5 GB now.")
    Hotdish::Web::Presenters::BackupsPresenter.drill_text(Hotdish::Backups::Schedule.default(1_i64)).should eq("Restore drills are off.")
    Hotdish::Web::Presenters::BackupsPresenter.drill_text(Hotdish::Backups::Schedule.default(1_i64).copy_with(drill_interval_days: 30)).should eq("Restore drills run every 30 days.")
  end
end
