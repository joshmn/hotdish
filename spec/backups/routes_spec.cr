require "../spec_helper"
require "../../src/hotdish/web/controllers/backups_controller"
require "./support/fake_s3"
require "./support/stubs"

module RouteSupport
  record Reply, status : Int32, body : String, headers : HTTP::Headers do
    def json : JSON::Any
      JSON.parse(body)
    end
  end

  def self.call(method : String, path : String, body : String? = nil, json : Bool = false, token : Bool = false) : Reply
    headers = HTTP::Headers.new
    if body
      headers["Content-Type"] = json ? "application/json" : "application/x-www-form-urlencoded"
      headers["Content-Length"] = body.bytesize.to_s
    end
    request = HTTP::Request.new(method, path, headers, body)
    io = IO::Memory.new
    context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(io))
    context.current_user = Hotdish::Auth::Identity.new(1_i64, "josh", token ? nil : 1_i64, "csrf-token", true, token ? "ci" : nil)
    routing = Hotdish::Web::RoutingHandler.new
    routing.next = Amber::Server.handler
    routing.call(context)
    context.response.close
    text = io.to_s
    Reply.new(context.response.status_code, text.partition("\r\n\r\n")[2], context.response.headers)
  end

  def self.setup : BackupSpecSupport::StubHost
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    host
  end

  def self.good_backup(vm_id : Int64, name : String = "web01") : Int64
    manifest = %({"version":1,"hotdish_version":"x","vm_name":"#{name}","created_at":"2026-01-01T00:00:00Z","ip":null,"image":null,"script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, name, "manual", "pending-#{Random::Secure.hex(4)}")
    Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 10 WHERE id = ?", "hotdish/#{name}/20260101T000000Z-#{id}/", manifest, "0" * 64, id)
    id
  end

  def self.rack : BackupSpecSupport::StubHost
    host = BackupSpecSupport::StubHost.new(BackupSpecSupport.add_host("rack"), "rack")
    host.arch = Hotdish.db.reader.query_one("SELECT arch FROM images WHERE id = 1", as: String)
    Hotdish::Hosts.register(host)
    host
  end

  def self.restore_json(id : Int64, body : String) : Reply
    call("POST", "/api/v1/backups/#{id}/restore", body, json: true)
  end
end

describe "api restore" do
  it "refuses a body without a valid mode" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    ["{}", %({"mode":""}), %({"mode":"nuke"}), %({"mode":5}), %({"as":"web02"})].each do |body|
      reply = RouteSupport.restore_json(backup_id, body)
      reply.status.should eq(422)
      reply.json["error"].as_s.should contain("mode must be in_place or new")
    end
    host.restores.should be_empty
  end

  it "makes in place restores say which vm they replace" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    [%({"mode":"in_place"}), %({"mode":"in_place","confirm":"web02"}), %({"mode":"in_place","confirm":5}), %({"mode":"in_place","as":"web01"})].each do |body|
      reply = RouteSupport.restore_json(backup_id, body)
      reply.status.should eq(422)
      reply.json["error"].as_s.should contain("confirm")
    end
    host.restores.should be_empty
    reply = RouteSupport.restore_json(backup_id, %({"mode":"in_place","confirm":"web01"}))
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    BackupSpecSupport.wait_idle
    host.restores.size.should eq(1)
    host.restores.first.mode.should eq(Hotdish::HostTypes::RestoreMode::InPlace)
  end

  it "makes new restores name the new vm" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    ["", %(, "as": ""), %(, "as": 7)].each do |extra|
      reply = RouteSupport.restore_json(backup_id, %({"mode":"new"#{extra}}))
      reply.status.should eq(422)
    end
    host.restores.should be_empty
    reply = RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-copy"}))
    reply.status.should eq(202)
    BackupSpecSupport.wait_idle
    host.restores.first.mode.should eq(Hotdish::HostTypes::RestoreMode::AsNew)
    host.restores.first.target_vm_name.should eq("web01-copy")
  end

  it "does not treat a missing as field as in place" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    RouteSupport.restore_json(backup_id, %({"mode":"new"})).status.should eq(422)
    host.restores.should be_empty
  end

  it "maps the other errors" do
    host = RouteSupport.setup
    RouteSupport.restore_json(9999_i64, %({"mode":"new","as":"x"})).status.should eq(404)
    vm_id = BackupSpecSupport.add_vm("web01", locked: true)
    backup_id = RouteSupport.good_backup(vm_id)
    RouteSupport.restore_json(backup_id, %({"mode":"in_place","confirm":"web01"})).status.should eq(409)
    RouteSupport.restore_json(backup_id, "not json").status.should eq(400)
    RouteSupport.restore_json(backup_id, %({"mode":"new","as":"Bad Name"})).status.should eq(422)
    host.restores.should be_empty
  end

  it "takes a host by name or id and an address" do
    local = RouteSupport.setup
    rack = RouteSupport.rack
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-a","host":"rack","address":"192.168.#{rack.id}0.9"}))
    reply.status.should eq(202)
    BackupSpecSupport.wait_idle
    Hotdish::Jobs.find(reply.json["job_id"].as_i64).not_nil!.host_id.should eq(rack.id)
    rack.restores.first.network.not_nil!.address.should eq("192.168.#{rack.id}0.9")
    reply = RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-b","host":#{rack.id}}))
    reply.status.should eq(202)
    BackupSpecSupport.wait_idle
    rack.restores.size.should eq(2)
    rack.restores.last.network.not_nil!.address.should start_with("192.168.#{rack.id}0.")
    local.restores.should be_empty
  end

  it "rejects unknown hosts, foreign addresses and hosts on in place restores" do
    local = RouteSupport.setup
    rack = RouteSupport.rack
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-a","host":"nope"}))
    reply.status.should eq(422)
    reply.json["error"].as_s.should eq("no host named nope")
    RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-a","host":"rack","address":"192.168.10.9"})).status.should eq(422)
    RouteSupport.restore_json(backup_id, %({"mode":"in_place","confirm":"web01","host":"rack"})).status.should eq(422)
    rack.online = false
    RouteSupport.restore_json(backup_id, %({"mode":"new","as":"web01-a","host":"rack"})).status.should eq(503)
    rack.restores.should be_empty
    local.restores.should be_empty
  end
end

describe "api backups" do
  it "starts a backup with 202 and lists backups" do
    host = RouteSupport.setup
    BackupSpecSupport.add_vm("web01")
    reply = RouteSupport.call("POST", "/api/v1/vms/web01/backups", "", json: true)
    reply.status.should eq(202)
    BackupSpecSupport.wait_idle
    host.backups.size.should eq(1)
    listed = RouteSupport.call("GET", "/api/v1/vms/web01/backups")
    listed.status.should eq(200)
    listed.json["backups"].as_a.size.should eq(1)
    RouteSupport.call("POST", "/api/v1/vms/nope/backups", "", json: true).status.should eq(404)
  end

  it "refuses to start a backup when the backup key is missing, like the web page does" do
    host = RouteSupport.setup
    File.delete(Hotdish::Keys.age_identity_path)
    BackupSpecSupport.add_vm("web01")
    reply = RouteSupport.call("POST", "/api/v1/vms/web01/backups", "", json: true)
    reply.status.should eq(503)
    reply.json["error"].as_s.should contain("the backup key is missing")
    BackupSpecSupport.wait_idle
    host.backups.should be_empty
  end
end

describe "backup key routes" do
  it "serves the private key to a browser session by POST, never cached" do
    RouteSupport.setup
    reply = RouteSupport.call("POST", "/backups/key/identity", "")
    reply.status.should eq(200)
    reply.body.should eq(Hotdish::Keys.age_identity)
    reply.headers["Cache-Control"].should eq("no-store")
    reply.headers["Content-Disposition"].should contain("attachment")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.key_download'", as: Int64).should eq(1)
  end

  it "refuses bearer token requests" do
    RouteSupport.setup
    reply = RouteSupport.call("POST", "/backups/key/identity", "", token: true)
    reply.status.should eq(403)
    reply.body.should_not contain("AGE-SECRET-KEY")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.key_download'", as: Int64).should eq(0)
  end

  it "refuses bearer token requests for the recovery kit" do
    RouteSupport.setup
    reply = RouteSupport.call("POST", "/backups/key/kit", "passphrase=correct-horse-battery", token: true)
    reply.status.should eq(403)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.recovery_kit'", as: Int64).should eq(0)
  end

  it "no longer answers GET for the identity" do
    RouteSupport.setup
    RouteSupport.call("GET", "/backups/key/identity").status.should eq(405)
  end

  it "closes the download once the key is confirmed" do
    RouteSupport.setup
    Hotdish::Settings.set("backup.age_key_confirmed", "true")
    reply = RouteSupport.call("POST", "/backups/key/identity", "")
    reply.status.should eq(302)
    reply.body.should_not contain("AGE-SECRET-KEY")
  end
end

describe "backup cancel route" do
  it "only cancels backup jobs" do
    host = RouteSupport.setup
    host.backup_delay = 400.milliseconds
    vm = Hotdish::VMs::Repo.find?(BackupSpecSupport.add_vm("web01")).not_nil!
    job_id = Hotdish::Backups::Service.backup_now(vm, Hotdish::Audit::Actor.system)
    RouteSupport.call("POST", "/backups/jobs/#{job_id}/cancel", "return=/backups").status.should eq(302)
    other = Hotdish::Jobs.enqueue("provision", host_id: 1_i64, actor: "x") { |_| sleep 300.milliseconds }
    RouteSupport.call("POST", "/backups/jobs/#{other}/cancel", "return=/backups").status.should eq(404)
    Hotdish::Jobs.cancel(other)
    BackupSpecSupport.wait_idle
  end
end

describe "backup pages" do
  it "never write to the database on GET" do
    RouteSupport.setup
    a = BackupSpecSupport.add_vm("web01")
    BackupSpecSupport.add_vm("web02")
    RouteSupport.good_backup(a)
    counts = -> { {"backups", "backup_schedules", "drills", "audit_log", "settings"}.map { |table| Hotdish.db.reader.query_one("SELECT COUNT(*) FROM #{table}", as: Int64) } }
    before = counts.call
    changes = Hotdish.db.reader.query_one("SELECT total_changes()", as: Int64)
    ["/backups", "/backups/key", "/backups/usage"].each do |path|
      reply = RouteSupport.call("GET", path)
      reply.status.should eq(200)
    end
    ["web01", "web02"].each do |name|
      reply = RouteSupport.call("GET", "/backups/vms/#{name}")
      reply.status.should eq(301)
      reply.headers["Location"].should eq("/vms/#{name}/protect#schedule")
    end
    RouteSupport.call("GET", "/api/v1/vms/web01/backups").status.should eq(200)
    counts.call.should eq(before)
  end
end

describe "html restore" do
  it "needs the typed vm name before restoring in place" do
    host = RouteSupport.setup
    backup_id = RouteSupport.good_backup(BackupSpecSupport.add_vm("web01"))
    reply = RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=nope")
    reply.status.should eq(302)
    host.restores.should be_empty
    RouteSupport.call("POST", "/backups/#{backup_id}/restore", "mode=in_place&typed_name=web01").status.should eq(302)
    BackupSpecSupport.wait_idle
    host.restores.size.should eq(1)
  end
end

describe "backup storage page" do
  it "adds up the bucket by VM, keeps deleted VMs and counts the panel database apart" do
    RouteSupport.setup
    Hotdish.db.writer.exec("INSERT INTO vms (id, host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (41, 1, 'web01', '52:54:00:00:04:01', 1, 2, 2048, 20, 'ready')")
    first = RouteSupport.good_backup(41_i64, "web01")
    second = RouteSupport.good_backup(41_i64, "web01")
    gone = RouteSupport.good_backup(41_i64, "old-db")
    Hotdish.db.writer.exec("UPDATE backups SET size_bytes = 3000000000, manifest = NULL WHERE id = ?", first)
    Hotdish.db.writer.exec("UPDATE backups SET size_bytes = 1000000000, manifest = NULL, incremental = 1 WHERE id = ?", second)
    Hotdish.db.writer.exec("UPDATE backups SET size_bytes = 4000000000, manifest = NULL, vm_id = NULL, vm_name = 'old-db', started_at = unixepoch() - 40 * 86400 WHERE id = ?", gone)
    Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_name, kind, object_prefix, status, size_bytes) VALUES (1, 'panel', 'database', 'db/1', 'succeeded', 5000000)")
    usage = Hotdish::Web::Presenters::BackupUsage.build
    usage.rows.map(&.name).should eq(["old-db", "web01"])
    usage.rows.first.deleted.should be_true
    usage.rows.last.full.should eq(1)
    usage.rows.last.changes.should eq(1)
    usage.total.should eq(8_000_000_000)
    usage.month.should eq(4_000_000_000)
    usage.database.should eq(5_000_000)
    usage.share(usage.rows.first).should eq("50%")
    reply = RouteSupport.call("GET", "/backups/usage")
    reply.status.should eq(200)
    reply.body.should contain("Backup storage")
    reply.body.should contain(%(<span class="fw-medium">old-db</span> <span class="small text-body-secondary">deleted</span>))
    reply.body.should contain("Sent in the last 30 days")
    RouteSupport.call("GET", "/backups").body.should contain(%(<a href="/backups/usage">See what uses the space</a>))
  end

  it "says a JSON body is too large instead of calling it malformed" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    id = RouteSupport.good_backup(vm_id)
    body = %({"mode":"#{"a" * Amber.settings.params.max_document_body_bytes}"})
    [RouteSupport.restore_json(id, body), RouteSupport.call("PUT", "/api/v1/vms/web01/backups/schedule", body, json: true)].each do |reply|
      reply.status.should eq(413)
      reply.json["error"].as_s.should contain("too large")
    end
  end
end
