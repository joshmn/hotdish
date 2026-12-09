require "./support/http"
require "../../src/hotdish/backups/service"

private def finished_backup(vm_id : Int64, started : Int64) : Int64
  id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "manual", "pending-#{Random::Secure.hex(4)}")
  Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', size_bytes = 2048, started_at = ?, finished_at = ? WHERE id = ?", "hotdish/web01/#{id}/", started, started + 30, id)
  id
end

private def ready_backups : Nil
  Hotdish::Settings.set("s3.bucket", "bkt")
  Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9")
  Hotdish::Settings.set("s3.path_style", "true")
  Hotdish::Settings.set("s3.prefix", "hotdish")
  Hotdish::Settings.set_secret("s3.access_key", "AK")
  Hotdish::Settings.set_secret("s3.secret_key", "SK")
  Dir.mkdir_p(Hotdish::Paths.keys)
  File.write(Hotdish::Keys.age_identity_path, "# public key: age1stub\nAGE-SECRET-KEY-STUB\n")
end

describe "the protect tab over HTTP" do
  before_each do
    WebHttp.setup
    ready_backups
  end

  it "renders the restore panel for ?restore= and not without it" do
    vm = WebHttp.vm("web01", locked: false)
    backup_id = finished_backup(vm.id, Time.utc.to_unix - 3600)
    browser = WebBrowser.session
    plain = browser.get("/vms/web01/protect")
    plain.status.should eq(200)
    plain.body.should contain(%(<aside class="card d-none" id="restore"))
    plain.body.should contain(%(href="/vms/web01/protect?restore=#{backup_id}#restore"))
    picked = browser.get("/vms/web01/protect?restore=#{backup_id}")
    picked.status.should eq(200)
    picked.body.should contain(%(<aside class="card" id="restore"))
    picked.body.should contain(%(method="post" action="/backups/#{backup_id}/restore"))
    picked.body.should contain(%(name="typed_name"))
    picked.body.should contain("data-restore-label")
  end

  it "shows the two restore modes as bordered cards with the checked one in primary when s3 is set up" do
    vm = WebHttp.vm("web01", locked: true)
    backup_id = finished_backup(vm.id, Time.utc.to_unix - 3600)
    body = WebBrowser.session.get("/vms/web01/protect?restore=#{backup_id}").body
    body.should_not contain("Restores can't run")
    body.scan(/data-restore-card>/).size.should eq(2)
    body.should match(/<div class="border border-primary rounded p-2 mb-2" data-restore-card>\s*<div class="form-check mb-0">\s*<input class="form-check-input" type="radio" name="mode" id="restore_mode_new" value="new" checked/)
    body.should match(/<div class="border rounded p-2 text-body-secondary" data-restore-card>\s*<div class="form-check mb-0">\s*<input class="form-check-input" type="radio" name="mode" id="restore_mode_in_place"/)
    body.should contain(%(<button class="btn btn-primary w-100" type="submit" data-restore-submit>Restore as ))
  end

  it "filters on ?show=" do
    vm = WebHttp.vm("web01")
    backup_id = finished_backup(vm.id, Time.utc.to_unix - 3600)
    body = WebBrowser.session.get("/vms/web01/protect?show=snapshots").body
    body.should contain(%(id="restore_point_backup_#{backup_id}"))
    body.should match(/<li class="[^"]*d-none" id="restore_point_backup_#{backup_id}"/)
    body.should contain(%(data-restore-filter="snapshots" aria-current="true"))
  end

  it "keeps restoring over a protected vm refused on the server too" do
    vm = WebHttp.vm("web01", locked: true)
    backup_id = finished_backup(vm.id, Time.utc.to_unix - 3600)
    reply = WebBrowser.session.post("/backups/#{backup_id}/restore", {"mode" => "in_place", "typed_name" => "web01", "return" => "/vms/web01/protect"})
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01/protect")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'restore'", as: Int64).should eq(0)
  end
end
