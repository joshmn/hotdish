require "./support/all"
require "./support/query_tracking"
require "../../src/hotdish/web/presenters/monitoring_forms"

module WebSpec
  def self.render_prepared_dashboard(dashboard : Hotdish::Web::Presenters::DashboardPage) : String
    context = env
    io = IO::Memory.new
    without_queries { ECR.embed "src/views/dashboard/index.ecr", io }
    io.to_s
  end

  def self.render_prepared_upcoming(upcoming_page : Hotdish::Web::Presenters::UpcomingPage) : String
    io = IO::Memory.new
    without_queries { ECR.embed "src/views/jobs/upcoming.ecr", io }
    io.to_s
  end
end

describe Hotdish::Web::Presenters::DashboardPage do
  it "keeps grouped activity and setup progress from the prepared database snapshot" do
    now = Time.local
    Hotdish.db.writer.exec("INSERT INTO jobs (id, host_id, kind, status, actor) VALUES (7, 1, 'vm.create', 'running', 'admin')")
    Hotdish.db.writer.exec("INSERT INTO job_phases (job_id, phase, at) VALUES (7, 'waiting for guest agent', ?)", now.to_unix)
    running = WebSpec.job.copy_with(subject_type: "host", subject_id: 1_i64, subject_label: WebSpec::XSS)
    yesterday = WebSpec.job(8_i64, "succeeded", "backup").copy_with(finished_at: now.to_unix - 86400)
    entries = [
      Hotdish::Web::Presenters::DashboardPresenter::ActivityEntry.new(now.to_unix, running),
      Hotdish::Web::Presenters::DashboardPresenter::ActivityEntry.new((now - 1.day).to_unix, yesterday),
    ]
    page = Hotdish::Web::Presenters::DashboardPage.build([] of Hotdish::Web::Presenters::HostRow, [] of Hotdish::Web::Presenters::VmRow, [] of Hotdish::Web::Presenters::DashboardPresenter::Attention, entries, {} of Int64 => Hotdish::Web::Presenters::CapacityPresenter::HostRoom, Hotdish::Web::Presenters::CapacityPresenter.preset)
    Hotdish.db.writer.exec("DELETE FROM job_phases WHERE job_id = 7")
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'failed' WHERE id = 7")
    page.activity.map(&.label).should eq(["Today", "Yesterday"])
    html = WebSpec.render_prepared_dashboard(page)
    html.should contain("Running, step 5 of 8, by admin")
    html.should contain(%(href="/hosts/1"))
    html.should contain(HTML.escape(WebSpec::XSS))
    html.should_not contain(WebSpec::XSS)
  end

  it "prepares overallocated host capacity and separates overflowing attention" do
    measure = Hotdish::Web::Presenters::CapacityPresenter::Measure
    room = Hotdish::Web::Presenters::CapacityPresenter::HostRoom.new(1_i64, measure.new(10_i64, nil, 8_i64, 8_i64), measure.new(0_i64, nil, 4096_i64, 4096_i64), measure.new(0_i64, 90_i64, 100_i64, 100_i64), 1, 0, "CPU", true, Time.utc.to_unix)
    attention = Array.new(7) { |i| Hotdish::Web::Presenters::DashboardPresenter::Attention.new("warning", "Notice #{i}", "Detail", "/hosts/1", "Open") }
    page = Hotdish::Web::Presenters::DashboardPage.build([WebSpec.host], [] of Hotdish::Web::Presenters::VmRow, attention, [] of Hotdish::Web::Presenters::DashboardPresenter::ActivityEntry, {1_i64 => room}, Hotdish::Web::Presenters::CapacityPresenter.preset)
    html = WebSpec.render_prepared_dashboard(page)
    html.should contain("2 more")
    html.should contain("Notice 6")
    html.should contain("Disk is 90% full")
    html.should contain(%(class="fw-medium text-warning-emphasis">None</span>))
    page.hosts.first.room_state.should eq("full")
  end
end

describe Hotdish::Web::Presenters::JobRow do
  it "prepares cancellation and queue text without later subject lookups" do
    job = WebSpec.job(status: "waiting", kind: "iso.download").copy_with(started_at: nil, subject_type: "host", subject_id: 1_i64, subject_label: "local", percent: 120.0)
    paths = { {"host", 1_i64} => "/hosts/1" }
    row = Hotdish::Web::Presenters::JobRow.build(job, paths, Hotdish::Jobs::Slots::Place.new(2, 1_i64, "local"), 100_i64)
    paths.clear
    WebSpec.without_queries do
      row.cancellable.should be_true
      row.finished.should be_false
      row.place_line.should eq("2nd in line on local")
      row.subject_path.should eq("/hosts/1")
      row.percent.should eq(100.0)
      row.elapsed.should be_nil
    end
  end

  it "retains completed duration and suppresses cancellation for finished work" do
    job = WebSpec.job(status: "succeeded", percent: nil).copy_with(created_at: 90_i64, started_at: 100_i64, finished_at: 130_i64)
    row = Hotdish::Web::Presenters::JobRow.build(job, {} of {String, Int64} => String, now: 500_i64)
    row.cancellable.should be_false
    row.finished.should be_true
    row.percent.should eq(100.0)
    row.elapsed.should eq(30)
  end
end

describe Hotdish::Web::Presenters::UpcomingPage do
  it "keeps the slot limit and hour groups prepared before settings change" do
    now = Time.local(2026, 12, 9, 8, 0, 0)
    items = Array.new(22) do |i|
      Hotdish::Web::Presenters::Upcoming::Item.new(now + (i // 11).hours, "backup", i.to_i64, "vm#{i}", 1_i64, "local")
    end
    Hotdish::Settings.set("jobs.heavy_per_host", "1")
    page = Hotdish::Web::Presenters::UpcomingPage.build(items, now)
    Hotdish::Settings.set("jobs.heavy_per_host", "10")
    html = WebSpec.render_prepared_upcoming(page)
    html.should contain("only 1 heavy job at once")
    html.scan(/scope="rowgroup"/).size.should eq(2)
    html.downcase.should contain("today, 8 am")
    html.downcase.should contain("today, 9 am")
  end
end

describe Hotdish::Web::Presenters::MonitoringCheckForm do
  it "keeps rejected input intact without applying the saved defaults again" do
    input = {"vm_id" => "99", "kind" => "tcp", "target" => WebSpec::XSS, "expected_status" => "", "interval_seconds" => "bad"}
    form = Hotdish::Web::Presenters::MonitoringCheckForm.build(input)
    input.clear
    form.vm.should eq("99")
    form.kind.should eq("tcp")
    form.target.should eq(WebSpec::XSS)
    form.expected.should eq("")
    form.interval.should eq("bad")
  end
end
