require "./support/http"
require "../../src/hotdish/web/routes/audit"
require "../../src/hotdish/web/routes/logs"

Hotdish::Web::Routes::Audit.draw
Hotdish::Web::Routes::Logs.draw

private def waiting_job(kind : String, host_id : Int64 = 1_i64) : Int64
  id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (?, ?, 'waiting', 'josh')", host_id, kind).last_insert_id
  Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, ?)", id, host_id)
  id
end

private def job_row(kind : String, status : String, host_id : Int64 = 1_i64, slots : Array(Int64) = [] of Int64) : Int64
  id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (?, ?, ?, 'josh')", host_id, kind, status).last_insert_id
  slots.each { |slot| Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, ?)", id, slot) }
  id
end

private def rows(body : String) : Array(Int64)
  body.scan(/<span class="d-block small text-body-secondary">#(\d+)<\/span>/).map(&.[1].to_i64)
end

describe "the jobs page" do
  before_each do
    WebHttp.setup
  end

  it "shows where a waiting job is in line" do
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    SpecSupport.hold_slots(1_i64)
    first = waiting_job("backup")
    second = waiting_job("restore")
    browser = WebBrowser.session
    index = browser.get("/jobs").body
    index.should contain("1st in line on local")
    index.should contain("2nd in line on local")
    show = browser.get("/jobs/#{second}").body
    show.should contain("2nd in line on local")
    api = WebBrowser.token("read")
    listed = api.get("/api/v1/jobs?status=waiting").json["jobs"].as_a
    listed.map { |job| job["id"].as_i64 }.should eq([second, first])
    listed.first["place"]["position"].as_i.should eq(2)
    listed.first["place"]["host_name"].as_s.should eq("local")
    api.get("/api/v1/jobs/#{first}").json["place"]["position"].as_i.should eq(1)
  end

  it "filters by status, kind and server, and the api takes the same filters" do
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'rack', 'remote', 'online')")
    backup = job_row("backup", "succeeded")
    drill = job_row("drill", "failed")
    move = job_row("vm.move", "running", 1_i64, [1_i64, 2_i64])
    snapshot = job_row("snapshot.create", "succeeded", 2_i64)
    create = job_row("vm.create", "queued")
    iso = job_row("iso.download", "waiting", 2_i64, [2_i64])
    power = job_row("vm.start", "succeeded")
    db_backup = job_row("db_backup", "cancelled")
    browser = WebBrowser.session

    rows(browser.get("/jobs").body).should eq([db_backup, power, iso, create, snapshot, move, drill, backup])
    rows(browser.get("/jobs?status=running").body).should eq([create, move])
    rows(browser.get("/jobs?status=waiting").body).should eq([iso])
    rows(browser.get("/jobs?status=failed").body).should eq([drill])
    rows(browser.get("/jobs?status=succeeded&kind=backups").body).should eq([backup])
    rows(browser.get("/jobs?kind=backups").body).should eq([db_backup, backup])
    rows(browser.get("/jobs?kind=restores").body).should eq([drill])
    rows(browser.get("/jobs?kind=moves").body).should eq([move])
    rows(browser.get("/jobs?kind=snapshots").body).should eq([snapshot])
    rows(browser.get("/jobs?kind=installs").body).should eq([create])
    rows(browser.get("/jobs?kind=images").body).should eq([iso])
    rows(browser.get("/jobs?kind=other").body).should eq([power])
    rows(browser.get("/jobs?host=2").body).should eq([iso, snapshot, move])
    rows(browser.get("/jobs?status=bogus&kind=nope&host=99").body).size.should eq(8)
    page = browser.get("/jobs?status=failed&kind=moves").body
    page.should contain("Nothing matches those filters.")
    page.should contain(%(<option value="failed" selected>Failed</option>))
    page.should contain(%(<option value="moves" selected>Moves</option>))
    page.should contain(%(<option value="2">rack</option>))

    api = WebBrowser.token("read")
    ids = ->(path : String) { api.get(path).json["jobs"].as_a.map { |job| job["id"].as_i64 } }
    ids.call("/api/v1/jobs?status=running").should eq([create, move])
    ids.call("/api/v1/jobs?kind=other").should eq([power])
    ids.call("/api/v1/jobs?host=rack").should eq([iso, snapshot, move])
    ids.call("/api/v1/jobs?host=2&kind=images&status=waiting").should eq([iso])
    ids.call("/api/v1/jobs?status=cancelled").should eq([db_backup])
    api.get("/api/v1/jobs?status=bogus").status.should eq(422)
    api.get("/api/v1/jobs?kind=bogus").status.should eq(422)
    api.get("/api/v1/jobs?host=nowhere").status.should eq(422)
  end
  it "shows progress, a cancel button and the log on a running job" do
    id = job_row("vm.move", "running")
    Hotdish.db.writer.exec("UPDATE jobs SET percent = 62.0, phase = 'Copying the disk', log = 'copy disk0' WHERE id = ?", id)
    browser = WebBrowser.session
    show = browser.get("/jobs/#{id}").body
    show.should contain(%(role="progressbar"))
    show.should contain("Copying the disk")
    show.should contain(%(action="/jobs/#{id}/cancel"))
    show.should contain("copy disk0")
    index = browser.get("/jobs").body
    index.should contain(%(aria-valuenow="62"))
    browser.get("/jobs/upcoming").status.should eq(200)
    audit = browser.get("/audit").body
    audit.should contain(%(href="/audit.csv?))
    audit.should contain(%(action="/audit/verify"))
    browser.get("/system/logs").status.should eq(200)
  end
end
