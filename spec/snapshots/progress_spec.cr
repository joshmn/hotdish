require "./support"

module SnapshotProgressSpec
  THIRD = "hd-20261201T140000Z"

  def self.job(kind : String, status : String, snapshot : String?, percent : Float64? = nil, error : String? = nil, finished_at : Int64? = nil, description : String = "") : Int64
    vm = Hotdish::VMs::Repo.find_by_name!("web01")
    params = {} of String => String
    params["snapshot"] = snapshot if snapshot
    params["description"] = description unless description.empty?
    Hotdish.db.writer.exec(
      "INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, percent, error, actor, finished_at) VALUES (1, ?, ?, ?, ?, ?, ?, ?, 'admin', ?)",
      vm.id, vm.name, kind, status, params.to_json, percent, error, finished_at
    ).last_insert_id
  end

  def self.tab : String
    WebBrowser.session.get("/vms/web01/protect").body
  end

  def self.row(body : String, name : String) : String
    start = body.index(%(id="restore_point_snapshot_#{name}")) || raise "no row for #{name}"
    opening = body.rindex("<li", start) || raise "no row start for #{name}"
    closing = body.index("</li>", start) || raise "no row end for #{name}"
    body[opening..closing]
  end
end

describe "snapshot progress on the snapshots tab" do
  describe "the presenter" do
    it "adds a pending row for a snapshot that is still being taken" do
      SnapshotSpec.setup
      WebHttp.vm("web01")
      info = Hotdish::HostTypes::SnapshotInfo.new(SnapshotSpec::FIRST, "", 1_796_126_400_i64, "running", 0_i64)
      id = SnapshotProgressSpec.job("snapshot.create", "running", SnapshotSpec::SECOND, description: "pre deploy")
      rows = Hotdish::Web::Presenters::SnapshotsPresenter.rows([info], Hotdish::Jobs.find(id))
      rows.map(&.name).should eq([SnapshotSpec::FIRST, SnapshotSpec::SECOND])
      rows[0].busy.should be_nil
      rows[0].current.should be_true
      pending = rows[1]
      pending.pending?.should be_true
      pending.current.should be_false
      busy = pending.busy.not_nil!
      busy.label.should eq("Taking")
      busy.job_id.should eq(id)
      busy.description.should eq("pre deploy")
      busy.percent.should be_nil
    end

    it "marks the row being deleted or rolled back to and keeps the percent" do
      SnapshotSpec.setup
      WebHttp.vm("web01")
      infos = [SnapshotSpec::FIRST, SnapshotSpec::SECOND].map { |name| Hotdish::HostTypes::SnapshotInfo.new(name, "", 1_796_126_400_i64, "running", 0_i64) }
      deleting = Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, Hotdish::Jobs.find(SnapshotProgressSpec.job("snapshot.delete", "running", SnapshotSpec::SECOND, 42.0)))
      deleting.size.should eq(2)
      deleting[0].busy.should be_nil
      deleting[1].busy.not_nil!.label.should eq("Deleting")
      deleting[1].busy.not_nil!.percent.should eq(42.0)
      reverting = Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, Hotdish::Jobs.find(SnapshotProgressSpec.job("snapshot.revert", "queued", SnapshotSpec::FIRST)))
      reverting[0].busy.not_nil!.label.should eq("Rolling back to this")
      reverting[1].busy.should be_nil
    end

    it "has no busy rows when nothing is running or the job is not a snapshot job" do
      SnapshotSpec.setup
      WebHttp.vm("web01")
      infos = [Hotdish::HostTypes::SnapshotInfo.new(SnapshotSpec::FIRST, "", 1_796_126_400_i64, "shutoff", 0_i64)]
      Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, nil).compact_map(&.busy).should be_empty
      other = Hotdish::Jobs.find(SnapshotProgressSpec.job("vm.restart", "running", SnapshotSpec::FIRST))
      Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, other).compact_map(&.busy).should be_empty
      done = Hotdish::Jobs.find(SnapshotProgressSpec.job("snapshot.delete", "succeeded", SnapshotSpec::FIRST))
      Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, done).compact_map(&.busy).should be_empty
      Hotdish::Web::Presenters::SnapshotsPresenter.rows(infos, nil)[0].state_text.should eq("VM was off")
    end

    it "finds a snapshot job that failed in the last hour, and only if it was the latest one" do
      SnapshotSpec.setup
      vm = WebHttp.vm("web01")
      now = Time.utc
      Hotdish::Web::Presenters::SnapshotsPresenter.failure(vm.id, now).should be_nil
      id = SnapshotProgressSpec.job("snapshot.delete", "failed", SnapshotSpec::FIRST, error: "the merge stopped", finished_at: now.to_unix - 120)
      failure = Hotdish::Web::Presenters::SnapshotsPresenter.failure(vm.id, now).not_nil!
      failure.job_id.should eq(id)
      failure.headline.should eq("Deleting #{SnapshotSpec::FIRST} failed.")
      failure.error.should eq("the merge stopped")
      Hotdish::Web::Presenters::SnapshotsPresenter.failure(vm.id, now + 2.hours).should be_nil
      SnapshotProgressSpec.job("vm.restart", "failed", nil, finished_at: now.to_unix)
      Hotdish::Web::Presenters::SnapshotsPresenter.failure(vm.id, now).not_nil!.job_id.should eq(id)
      SnapshotProgressSpec.job("snapshot.create", "succeeded", SnapshotSpec::SECOND, finished_at: now.to_unix)
      Hotdish::Web::Presenters::SnapshotsPresenter.failure(vm.id, now).should be_nil
    end
  end

  describe "the tab" do
    it "shows a pending Taking row with an indeterminate bar wired to the job" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      id = SnapshotProgressSpec.job("snapshot.create", "running", SnapshotSpec::SECOND, description: "before <php>")
      body = SnapshotProgressSpec.tab
      row = SnapshotProgressSpec.row(body, SnapshotSpec::SECOND)
      row.should contain(%(data-job-id="#{id}"))
      row.should contain(">Taking</span>")
      row.should contain("progress-bar-striped progress-bar-animated")
      row.should contain("data-job-progress")
      row.should contain("before &lt;php&gt;")
      row.should_not contain("Roll back")
      body.index(SnapshotSpec::FIRST).not_nil!.should be < body.index(SnapshotSpec::SECOND).not_nil!
      body.should contain(%(<p class="text-body-secondary d-none" data-restore-none="snapshots">No snapshots yet.))
    end

    it "shows Deleting with the percent on the row being deleted" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      id = SnapshotProgressSpec.job("snapshot.delete", "running", SnapshotSpec::FIRST, 37.5)
      body = SnapshotProgressSpec.tab
      row = SnapshotProgressSpec.row(body, SnapshotSpec::FIRST)
      row.should contain(%(data-job-id="#{id}"))
      row.should contain(">Deleting</span>")
      row.should contain("37.5%")
      row.should contain(%(aria-valuenow="38"))
      row.should contain("width: 37.5%")
      row.should_not contain("progress-bar-striped")
      SnapshotProgressSpec.row(body, SnapshotSpec::SECOND).should_not contain("data-job-id")
    end

    it "shows Rolling back to this with the percent on the target row" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      id = SnapshotProgressSpec.job("snapshot.revert", "running", SnapshotSpec::FIRST, 60.0)
      body = SnapshotProgressSpec.tab
      row = SnapshotProgressSpec.row(body, SnapshotSpec::FIRST)
      row.should contain(%(data-job-id="#{id}"))
      row.should contain(">Rolling back to this</span>")
      row.should contain("60%")
      row.should contain("width: 60.0%")
      SnapshotProgressSpec.row(body, SnapshotSpec::SECOND).should_not contain("Rolling back to this")
    end

    it "shows plain states and no busy rows when nothing is happening" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      host.add_snapshot("web01", SnapshotSpec::SECOND)
      body = SnapshotProgressSpec.tab
      body.should_not contain("data-job-id")
      body.should_not contain("data-job-progress")
      body.should_not contain(">Taking</span>")
      body.should_not contain(">Deleting</span>")
      body.should_not contain("alert-danger")
      SnapshotProgressSpec.row(body, SnapshotSpec::FIRST).should contain("by hand")
      SnapshotProgressSpec.row(body, SnapshotSpec::FIRST).should contain(%(<span class="text-body-secondary text-break">by hand, on local</span>))
    end

    it "shows a dismissible notice for a snapshot job that just failed" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      host.add_snapshot("web01", SnapshotSpec::FIRST)
      id = SnapshotProgressSpec.job("snapshot.revert", "failed", SnapshotSpec::FIRST, error: "web01: backing file is missing", finished_at: Time.utc.to_unix - 60)
      body = SnapshotProgressSpec.tab
      body.should contain("alert alert-danger alert-dismissible")
      body.should contain("Rolling back to #{SnapshotSpec::FIRST} failed. web01: backing file is missing.")
      body.should contain(%(href="/jobs/#{id}">Open job</a>))
      body.should contain(%(data-bs-dismiss="alert"))
    end

    it "drops the notice once the failure is more than an hour old" do
      host = SnapshotSpec.setup
      WebHttp.vm("web01")
      SnapshotProgressSpec.job("snapshot.create", "failed", SnapshotProgressSpec::THIRD, error: "no space", finished_at: Time.utc.to_unix - 7200)
      SnapshotProgressSpec.tab.should_not contain("alert-danger")
    end
  end
end
