require "./support/http"

private def waiting_job(kind : String, host_id : Int64 = 1_i64) : Int64
  id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (?, ?, 'waiting', 'josh')", host_id, kind).last_insert_id
  Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, ?)", id, host_id)
  id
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
end
