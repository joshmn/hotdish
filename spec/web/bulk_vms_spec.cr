require "../snapshots/support"

private def setup : Hotdish::FakeHost
  host = SnapshotSpec.setup
  Hotdish::Settings.set("s3.bucket", "bkt")
  Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
  Hotdish::Settings.set("s3.path_style", "true")
  Hotdish::Settings.set("s3.prefix", "hotdish")
  Hotdish::Settings.set_secret("s3.access_key", "AK")
  Hotdish::Settings.set_secret("s3.secret_key", "SK")
  Dir.mkdir_p(Hotdish::Paths.keys)
  File.write(Hotdish::Keys.age_identity_path, "# public key: age1stub\nAGE-SECRET-KEY-STUB\n")
  {"web01", "db01", "build01"}.each { |name| WebHttp.vm(name) }
  host
end

private def flash(reply : WebBrowser::Reply) : {String, String}?
  cookie = reply.headers.get?("Set-Cookie").try(&.find(&.starts_with?("hotdish_flash=")))
  return unless cookie
  raw = cookie.lchop("hotdish_flash=").split(';').first
  list = Array({String, String}).from_json(URI.decode_www_form(raw))
  list.last?
end

private def bulk_form(action : String, names : Array(String), extra : Hash(String, String) = {} of String => String) : String
  URI::Params.build do |params|
    params.add("action", action)
    names.each { |name| params.add("vm_names[]", name) }
    extra.each { |key, value| params.add(key, value) }
  end
end

private def post_bulk(browser : WebBrowser, action : String, names : Array(String), extra : Hash(String, String) = {} of String => String, with_csrf : Bool = true) : WebBrowser::Reply
  headers = {"Content-Type" => "application/x-www-form-urlencoded"}
  body = bulk_form(action, names, extra)
  body += "&_csrf=#{URI.encode_www_form(browser.csrf.not_nil!)}" if with_csrf && browser.csrf
  browser.send("POST", "/vms/bulk", body, headers)
end

private def audit_rows(action : String) : Array(Hash(String, String))
  Hotdish.db.reader.query_all("SELECT details FROM audit_log WHERE action = ?", action, as: String).map { |text| Hash(String, String).from_json(text) }
end

private def audit_count(action : String) : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ?", action).as(Int64)
end

describe "bulk actions over the web form" do
  it "snapshots several VMs without waiting and says how many were queued" do
    host = setup
    reply = post_bulk(WebBrowser.session, "snapshot", ["web01", "db01"])
    reply.status.should eq(302)
    reply.location.should eq("/vms")
    flash(reply).should eq({"success", "Snapshots queued for 2 VMs."})
    Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
    host.snapshots("web01").size.should eq(1)
    host.snapshots("db01").size.should eq(1)
    audit_count("snapshot.create").should eq(2)
    audit_count("vm.bulk").should eq(1)
    audit_rows("vm.bulk").first.should eq({"action" => "snapshot", "count" => "2", "ok" => "2", "failed" => "0"})
  end

  it "reports the VMs that couldn't be snapshotted while queueing the rest" do
    host = setup
    5.times { |index| host.add_snapshot("db01", "hd-2026120112000#{index}Z") }
    reply = post_bulk(WebBrowser.session, "snapshot", ["web01", "db01"])
    kind, message = flash(reply).not_nil!
    kind.should eq("warning")
    message.should eq("Snapshot queued for web01. db01 already has 5 snapshots. Delete one first.")
    Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
    host.snapshots("web01").size.should eq(1)
    host.snapshots("db01").size.should eq(5)
    audit_rows("vm.bulk").first["failed"].should eq("1")
  end

  it "queues a backup for each VM and says why one was refused" do
    setup
    db01 = Hotdish::VMs::Repo.find_by_name!("db01")
    Hotdish::Backups::Store.begin_backup(1_i64, db01.id, "db01", "manual", "hotdish", Time.utc).should_not be_nil
    reply = post_bulk(WebBrowser.session, "backup", ["web01", "db01"], {"q" => "web", "sort" => "cpu", "dir" => "desc"})
    reply.location.should eq("/vms?q=web&sort=cpu&dir=desc")
    kind, message = flash(reply).not_nil!
    kind.should eq("warning")
    message.should eq("Backup queued for web01. db01 already has a backup running or waiting to start.")
    Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
    audit_count("backup.start").should eq(1)
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM backups WHERE vm_name = 'web01'").as(Int64).should eq(1)
  end

  it "says so when backups aren't set up" do
    setup
    File.delete(Hotdish::Keys.age_identity_path)
    kind, message = flash(post_bulk(WebBrowser.session, "backup", ["web01", "db01"])).not_nil!
    kind.should eq("danger")
    message.should start_with("No backups were queued. web01: backups can't run: the backup key is missing.")
    audit_count("backup.start").should eq(0)
  end

  it "reboots running VMs together and reports the one that's off" do
    setup
    reply = post_bulk(WebBrowser.session, "reboot", ["web01", "db01", "build01"])
    kind, message = flash(reply).not_nil!
    kind.should eq("warning")
    message.should eq("Rebooted 2 VMs. build01: build01 isn't running.")
    audit_count("vm.reboot").should eq(3)
    audit_rows("vm.bulk").first.should eq({"action" => "reboot", "count" => "3", "ok" => "2", "failed" => "1"})
  end

  it "still reboots a protected VM" do
    setup
    Hotdish.db.writer.exec("UPDATE vms SET protected = 1 WHERE name = 'web01'")
    flash(post_bulk(WebBrowser.session, "reboot", ["web01"])).should eq({"success", "Rebooted web01."})
  end

  it "reports a VM that's busy instead of raising" do
    setup
    vm = Hotdish::VMs::Repo.find_by_name!("web01")
    Hotdish::VMs::Locks.try_hold(vm.host_id, vm.name).should be_true
    begin
      kind, message = flash(post_bulk(WebBrowser.session, "reboot", ["web01", "db01"])).not_nil!
      kind.should eq("warning")
      message.should eq("Rebooted db01. web01 is busy with another job. Try again in a moment.")
    ensure
      Hotdish::VMs::Locks.release(vm.host_id, vm.name)
    end
  end

  it "reports a name that doesn't exist and carries on with the rest" do
    setup
    reply = post_bulk(WebBrowser.session, "reboot", ["web01", "ghost"])
    flash(reply).should eq({"warning", "Rebooted web01. ghost: there's no VM with that name."})
    audit_rows("vm.bulk").first.should eq({"action" => "reboot", "count" => "2", "ok" => "1", "failed" => "1"})
  end

  it "gives up on a reboot that takes too long and says it may still be going" do
    host = setup
    original = Hotdish::Web::BulkActions.reboot_timeout
    Hotdish::Web::BulkActions.reboot_timeout = 50.milliseconds
    begin
      gate = Channel(Nil).new
      slow = SlowRebootHost.new(host, gate)
      Hotdish::Hosts.clear
      Hotdish::Hosts.register(slow)
      kind, message = flash(post_bulk(WebBrowser.session, "reboot", ["web01"])).not_nil!
      kind.should eq("danger")
      message.should eq("Nothing was rebooted. web01: didn't finish rebooting in time, it may still be going.")
      gate.close
      Hotdish::Jobs.wait_for_idle(5.seconds)
    ensure
      Hotdish::Web::BulkActions.reboot_timeout = original
    end
  end

  it "refuses more than 50 VMs and does nothing" do
    setup
    names = (1..51).map { |index| "vm#{index}" }
    reply = post_bulk(WebBrowser.session, "reboot", names)
    reply.status.should eq(302)
    flash(reply).should eq({"danger", "Bulk actions take 50 VMs at most, you picked 51."})
    audit_count("vm.reboot").should eq(0)
    audit_count("vm.bulk").should eq(0)
  end

  it "takes exactly 50 names and reports the ones that don't exist" do
    setup
    names = ["web01"] + (1..49).map { |index| "vm#{index}" }
    kind, message = flash(post_bulk(WebBrowser.session, "reboot", names)).not_nil!
    kind.should eq("warning")
    message.should start_with("Rebooted web01. vm1: there's no VM with that name.")
    message.should end_with("46 more failed.")
  end

  it "counts a repeated name once" do
    setup
    flash(post_bulk(WebBrowser.session, "reboot", ["web01", "web01", " web01 "])).should eq({"success", "Rebooted web01."})
    audit_count("vm.reboot").should eq(1)
  end

  it "asks for at least one VM" do
    setup
    reply = post_bulk(WebBrowser.session, "reboot", [] of String)
    flash(reply).should eq({"danger", "Pick at least one VM."})
  end

  it "refuses an action it doesn't know" do
    setup
    reply = post_bulk(WebBrowser.session, "delete", ["web01"])
    flash(reply).should eq({"danger", "The action has to be snapshot, backup or reboot."})
    Hotdish::VMs::Repo.find_by_name?("web01").should_not be_nil
  end

  it "needs a CSRF token" do
    setup
    reply = post_bulk(WebBrowser.session, "reboot", ["web01"], with_csrf: false)
    reply.status.should eq(403)
    audit_count("vm.reboot").should eq(0)
    audit_count("vm.bulk").should eq(0)
  end

  it "needs a signed in user" do
    setup
    reply = WebBrowser.new.post("/vms/bulk", {"action" => "reboot", "vm_names[]" => "web01"}, with_csrf: false)
    reply.location.should eq("/login")
    audit_count("vm.reboot").should eq(0)
  end

  it "only sends the browser back to the list, with filters from the allowed set" do
    setup
    reply = post_bulk(WebBrowser.session, "reboot", ["web01"], {"return" => "https://evil.test/", "view" => "running", "sort" => "bogus"})
    reply.location.should eq("/vms?view=running")
  end
end

describe "bulk actions over the api" do
  it "returns a result for every VM" do
    setup
    reply = WebBrowser.token.post_json("/api/v1/vms/bulk", {action: "reboot", vm_names: ["web01", "build01", "ghost"]}.to_json)
    reply.status.should eq(200)
    body = reply.json
    body["action"].as_s.should eq("reboot")
    body["ok"].as_i.should eq(1)
    body["failed"].as_i.should eq(2)
    results = body["results"].as_a
    results.map(&.["name"].as_s).should eq(["web01", "build01", "ghost"])
    results.map(&.["ok"].as_bool).should eq([true, false, false])
    results[0]["message"].as_s.should eq("rebooted")
    results[1]["message"].as_s.should eq("build01: build01 isn't running")
    results[2]["message"].as_s.should eq("there's no VM with that name")
    audit_count("vm.bulk").should eq(1)
  end

  it "takes the names as a form array too" do
    setup
    reply = WebBrowser.token.post("/api/v1/vms/bulk", {"action" => "snapshot", "vm_names[]" => "web01"})
    reply.status.should eq(200)
    reply.json["results"].as_a.map(&.["message"].as_s).should eq(["snapshot queued"])
    Hotdish::Jobs.wait_for_idle(10.seconds)
  end

  it "answers 422 over the cap, with nothing done" do
    setup
    names = (1..51).map { |index| "vm#{index}" }
    reply = WebBrowser.token.post_json("/api/v1/vms/bulk", {action: "reboot", vm_names: names}.to_json)
    reply.status.should eq(422)
    reply.json["error"].as_s.should contain("50 VMs at most")
    audit_count("vm.bulk").should eq(0)
  end

  it "answers 422 for no names and for a bad action" do
    setup
    browser = WebBrowser.token
    browser.post_json("/api/v1/vms/bulk", {action: "reboot", vm_names: [] of String}.to_json).status.should eq(422)
    browser.post_json("/api/v1/vms/bulk", {action: "format", vm_names: ["web01"]}.to_json).status.should eq(422)
    browser.post_json("/api/v1/vms/bulk", "{}").status.should eq(422)
  end

  it "refuses a read only token" do
    setup
    reply = WebBrowser.token("read").post_json("/api/v1/vms/bulk", {action: "reboot", vm_names: ["web01"]}.to_json)
    reply.status.should eq(403)
    audit_count("vm.reboot").should eq(0)
  end

  it "needs a CSRF token for a session" do
    setup
    reply = WebBrowser.session.post_json("/api/v1/vms/bulk", {action: "reboot", vm_names: ["web01"]}.to_json, with_csrf: false)
    reply.status.should eq(403)
    audit_count("vm.reboot").should eq(0)
  end
end

class SlowRebootHost < Hotdish::FakeHost
  def initialize(source : Hotdish::FakeHost, @gate : Channel(Nil))
    super(source.id, source.name, 0.0, 3)
  end

  def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
    @gate.receive?
    super
  end
end
