require "./support/all"

private alias Presenter = Hotdish::Web::Presenters::BackupsPresenter

module WebSpec
  def self.render_protect(page : Hotdish::Web::Presenters::VmPage, query : String = "") : String
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/vms/web01/protect#{query.empty? ? "" : "?#{query}"}"), HTTP::Server::Response.new(IO::Memory.new))
    context.current_user = Hotdish::Auth::Identity.new(1_i64, "admin", 1_i64, "csrf-token-value", true)
    io = IO::Memory.new
    details = Hotdish::Web::Presenters::VMDetails.new(page, context.request.query_params)
    chart_controls = Hotdish::Web::Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
    WebSpec.without_queries { ECR.embed "src/views/vms/show.ecr", io }
    io.to_s
  end
end

private def stored(id : Int64, started : Int64, status : String = "succeeded", incremental : Bool = false, parent : Int64? = nil, kind : String = "scheduled") : Hotdish::Backups::Backup
  Hotdish::Backups::Backup.new(id, 1_i64, 1_i64, "web01", kind, "hotdish/web01/#{id}/", status, 1_048_576_i64, "0" * 64, 65_000_i64, "{}", nil, nil, started, started + 60, parent, incremental)
end

private def protect_page(vm : Hotdish::VMs::VM, backups : Array(Hotdish::Backups::Backup), snapshots : Array(Hotdish::HostTypes::SnapshotInfo) = [] of Hotdish::HostTypes::SnapshotInfo, hosts : Array(Presenter::HostChoice)? = nil, ready : Bool = true) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, "protect")
  page.host_name = "local"
  page.state = "running"
  chains = Presenter.chain_infos(backups)
  items = backups.map { |backup| Presenter::Item.new(backup, nil, chains[backup.id]?) }
  readiness = Presenter::Readiness.new(ready, false, ready, 1_i64)
  choices = hosts || [Presenter::HostChoice.new(1_i64, "local"), Presenter::HostChoice.new(2_i64, "rack"), Presenter::HostChoice.new(3_i64, "spare", "offline")]
  free = [Presenter::FreeIp.new("10.0.0.21", 1_i64, "10.0.0.0/24")]
  page.backups_tab = Presenter::Tab.new(vm, readiness, items, Hotdish::Backups::Schedule.default(vm.id), 1_700_100_000_i64, nil, choices, 1_i64, free, false, "web01-restored", 10_i64 * Hotdish::Backups::GIB)
  page.snapshots = snapshots
  page.snapshot_rows = Hotdish::Web::Presenters::SnapshotsPresenter.rows(snapshots, nil)
  page
end

private def now : Int64
  Time.utc.to_unix
end

private def aside(html : String) : String
  start = html.index(%(<aside class="card)) || raise "no restore panel"
  html[start, html.index!("</aside>", start) - start]
end

private def row_html(html : String, id : String) : String
  start = html.index(%(id="#{id}")) || raise "no row #{id}"
  opening = html.rindex!("<li", start)
  html[opening, html.index!("</li>", start) - opening]
end

describe "the protect tab restore points" do
  it "builds one list from backups and snapshots, grouped by day, with a summary strip" do
    snapshot = Hotdish::HostTypes::SnapshotInfo.new("hd-20261207T160500Z", "before php upgrade", now - 3 * 3600, "running", 3_000_000_000_i64)
    full = stored(1_i64, now - 3 * 86_400)
    changes = stored(2_i64, now - 2 * 3600, incremental: true, parent: 1_i64)
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [changes, full], [snapshot]))
    html.should contain(%(<h2 class="h5 mb-0">Restore points</h2>))
    html.should contain("Snapshots live on local and roll back in seconds. Backups are encrypted copies in your bucket and survive losing the host.")
    html.should contain(%(<dt class="small fw-normal text-body-secondary">Schedule</dt>))
    html.should contain("Every day at 03:00 <a class=\"ms-2 small\" href=\"#schedule\" data-schedule-open>Edit</a>")
    html.should contain("7 daily, 4 weekly")
    html.should contain("2 backups, 10 GB")
    html.should contain(%(<dt class="small fw-normal text-body-secondary">Last restore drill</dt>))
    html.should contain("Never")
    html.should contain(%(<h3 class="h6 fw-medium text-body-secondary border-bottom px-2 pb-1 mt-3 mb-0">))
    html.should_not contain("<table")
    html.scan(%(data-restore-row)).size.should eq(3)
    row_html(html, "restore_point_backup_2").should contain(%(Changes only, 1 MB <span class="text-body-secondary">on top of the #{Presenter::ChainInfo.new(false, 0, 0_i64, 0, false, full.started_at).base_date} full copy</span>))
    row_html(html, "restore_point_backup_2").should contain(%(<span class="font-monospace" title=))
    row_html(html, "restore_point_backup_2").should contain(%(>#{Presenter.time_label(changes.started_at)}</span>))
    row_html(html, "restore_point_backup_1").should contain("Full copy, 1 MB")
    row_html(html, "restore_point_backup_1").should_not contain("scheduled")
    row_html(html, "restore_point_snapshot_hd-20261207T160500Z").should contain(%(<span class="text-break">before php upgrade</span> <span class="text-body-secondary text-break">by hand, 2.8 GB on local</span>))
  end

  it "puts take a snapshot and back up now in the page header, with the snapshot form in a modal" do
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [stored(1_i64, now - 3600)]))
    header = html[0, html.index!("VM sections")]
    header.should contain(%(<button class="btn btn-outline-secondary text-nowrap" type="button" data-bs-toggle="modal" data-bs-target="#modal_take_snapshot">Take a snapshot</button>))
    header.should contain(%(<button class="btn btn-outline-secondary text-nowrap" type="submit">Back up now</button>))
    header.should_not contain(">Reboot</button>")
    html.should contain(%(<div class="modal fade" id="modal_take_snapshot"))
    html.should contain(%(<form class="modal-content" method="post" action="/vms/web01/snapshots">))
    html.should contain(%(Description <span class="text-body-secondary fw-normal">(optional)</span>))
    html.should contain(%(<button class="btn btn-primary" type="submit">Take snapshot</button>))
    html.should contain(%(<h2 class="modal-title fs-5" id="modal_take_snapshot_title">Take a snapshot of web01</h2>))
  end

  it "notes a weekly backup and when it stops being kept, and a retry after a failed run" do
    retry_day = Time.local.at_beginning_of_day.shift(days: -4) + 12.hours
    first_try = stored(3_i64, retry_day.to_unix, "failed").copy_with(error: "upload timed out")
    second_try = stored(4_i64, first_try.started_at + 1200)
    weekly = stored(5_i64, retry_day.shift(weeks: -1).to_unix)
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [second_try, first_try, weekly]))
    html.should_not contain("restore_point_backup_3")
    row_html(html, "restore_point_backup_4").should contain(%(<span class="text-warning-emphasis">second try, the #{Presenter.time_label(first_try.started_at)} run timed out</span>))
    row_html(html, "restore_point_backup_5").should contain("weekly, kept until")
  end

  it "marks the selected backup and says so on its button" do
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [stored(2_i64, now - 3600), stored(1_i64, now - 7200)]), "restore=1")
    row = row_html(html, "restore_point_backup_1")
    row.should contain("bg-primary-subtle")
    row.should contain(%(class="btn btn-sm btn-outline-primary"))
    row.should contain(">Selected</a>")
    row_html(html, "restore_point_backup_2").should contain(">Restore</a>")
  end

  it "says the chain is broken instead of offering a restore" do
    orphan = stored(2_i64, now - 3600, incremental: true, parent: 99_i64)
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [orphan]))
    row = row_html(html, "restore_point_backup_2")
    row.should contain("A backup it builds on is gone, so it can't be restored.")
    row.should contain("text-warning-emphasis")
    row.should_not contain("data-restore-open")
    html.should_not contain("data-restore-panel")
  end

  it "keeps the live progress for a running backup and the error for a failed one" do
    running = Presenter::Item.new(nil, WebSpec.job(kind: "backup", percent: 40.0))
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600, "failed")])
    tab = page.backups_tab || raise "no tab"
    page.backups_tab = tab.copy_with(items: [running, Presenter::Item.new(stored(1_i64, now - 3600, "failed").copy_with(error: WebSpec::XSS), nil)])
    html = WebSpec.render_protect(page)
    html.should contain(%(data-backups-job="7"))
    html.should contain(%(aria-valuenow="40"))
    html.should contain("&lt;script&gt;alert(1)&lt;/script&gt;")
    html.should_not contain("<script>alert")
    html.should contain(%(<span class="dot bg-danger"></span>Failed))
  end

  it "shows the empty state for each filter and no panel without a restorable backup" do
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [] of Hotdish::Backups::Backup))
    html.should contain(%(<p class="text-body-secondary" data-restore-none="all">Nothing to restore from yet.))
    html.should contain(%(<p class="text-body-secondary d-none" data-restore-none="backups">))
    html.should_not contain("data-restore-panel")
    WebSpec.render_protect(protect_page(WebSpec.vm, [] of Hotdish::Backups::Backup), "show=snapshots").should contain(%(<p class="text-body-secondary" data-restore-none="snapshots">No snapshots yet.</p>))
  end
end

describe "the protect tab filters" do
  snapshot = Hotdish::HostTypes::SnapshotInfo.new("hd-20261207T160500Z", "", now - 3 * 3600, "running", 3_000_000_000_i64)

  it "renders every row and hides the ones the filter leaves out" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 86_400 * 2), stored(2_i64, now - 86_400 * 3)], [snapshot])
    snapshots_only = WebSpec.render_protect(page, "show=snapshots")
    row_html(snapshots_only, "restore_point_snapshot_hd-20261207T160500Z").should_not contain("d-none")
    row_html(snapshots_only, "restore_point_backup_1").should contain(" d-none")
    row_html(snapshots_only, "restore_point_backup_2").should contain(" d-none")
    snapshots_only.should contain(%(class="btn btn-outline-secondary active" href="/vms/web01/protect?show=snapshots#restore-points" data-restore-filter="snapshots" aria-current="true"))
    snapshots_only.scan(%(<div data-restore-day class="d-none">)).size.should eq(2)
    backups_only = WebSpec.render_protect(page, "show=backups")
    row_html(backups_only, "restore_point_snapshot_hd-20261207T160500Z").should contain(" d-none")
    row_html(backups_only, "restore_point_backup_1").should_not contain("d-none")
    all = WebSpec.render_protect(page, "show=whatever")
    all.should contain(%(href="/vms/web01/protect#restore-points" data-restore-filter="all" aria-current="true"))
    all.should_not contain(%(<div data-restore-day class="d-none">))
  end

  it "shows only the newest twenty and offers the rest" do
    backups = (1..25).map { |index| stored(index.to_i64, now - index.to_i64 * 3600) }
    page = protect_page(WebSpec.vm, backups)
    html = WebSpec.render_protect(page)
    html.should contain(%(data-restore-limit="20"))
    html.should contain(%(<form class="mt-3" method="get" action="/vms/web01/protect#restore-points" data-restore-older>))
    html.should contain(%(<input type="hidden" name="older" value="1">))
    html.should contain(%(<button class="btn btn-outline-secondary" type="submit">Show <span data-restore-older-count>5</span> older</button>))
    html.scan(/<li class="[^"]*d-none" id="restore_point_backup_/).size.should eq(5)
    expanded = WebSpec.render_protect(page, "older=1")
    expanded.scan(/<li class="[^"]*d-none" id="restore_point_backup_/).size.should eq(0)
    expanded.should contain(%(<form class="mt-3 d-none" method="get" action="/vms/web01/protect#restore-points" data-restore-older>))
    expanded.should contain(%(type="submit">Show <span data-restore-older-count>0</span> older</button>))
  end
end

describe "the restore panel" do
  it "stays hidden until a backup is picked, and then opens from the url on the server" do
    page = protect_page(WebSpec.vm, [stored(2_i64, now - 8 * 3600 - 40 * 60 - 30), stored(1_i64, now - 86_400 * 2)])
    closed = WebSpec.render_protect(page)
    aside(closed).should start_with(%(<aside class="card d-none" id="restore"))
    closed.should_not contain("bg-primary-subtle")
    opened = WebSpec.render_protect(page, "restore=1")
    aside(opened).should start_with(%(<aside class="card" id="restore"))
    aside(opened).should contain(%(action="/backups/1/restore"))
    aside(opened).should contain(%(<h2 class="h5 mb-0" id="restore_title" tabindex="-1">Restore <span data-restore-label>#{Presenter.when_label(now - 86_400 * 2)}</span></h2>))
    row_html(opened, "restore_point_backup_1").should contain("bg-primary-subtle")
    row_html(opened, "restore_point_backup_1").should contain(%(aria-current="true" data-restore-open))
    row_html(opened, "restore_point_backup_2").should_not contain("bg-primary-subtle")
    row_html(opened, "restore_point_backup_2").should_not contain("aria-current")
    opened.should contain(%(href="/vms/web01/protect?restore=2#restore"))
  end

  it "tells how old the data is" do
    page = protect_page(WebSpec.vm, [stored(2_i64, now - 8 * 3600 - 40 * 60 - 30)])
    html = aside(WebSpec.render_protect(page, "restore=2"))
    html.should contain(%(<span data-restore-age>8 h 40 min</span> old. Anything written to web01 since then is not in it.))
  end

  it "ignores a restore that is unknown, not restorable or not a number" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600), stored(2_i64, now - 7200, "failed")])
    ["restore=99", "restore=2", "restore=abc", "restore="].each do |query|
      html = WebSpec.render_protect(page, query)
      aside(html).should start_with(%(<aside class="card d-none"))
      html.should_not contain("bg-primary-subtle")
    end
  end

  it "keeps the filter and the selection in the links" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    html = WebSpec.render_protect(page, "show=backups&restore=1")
    html.should contain(%(href="/vms/web01/protect?show=backups&amp;restore=1#restore"))
    html.should contain(%(href="/vms/web01/protect?restore=1#restore-points" data-restore-filter="all"))
    html.should contain(%(href="/vms/web01/protect?show=snapshots&amp;restore=1#restore-points"))
  end

  it "disables restoring over a protected vm and says why" do
    page = protect_page(WebSpec.vm(locked: true), [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain(%(id="restore_mode_in_place" value="in_place" autocomplete="off" data-restore-mode disabled>))
    html.should contain("Turn off protection first. This replaces its disk.")
    html.should_not contain("typed_name")
    html.should contain(%(<input class="form-check-input" type="radio" name="mode" id="restore_mode_new" value="new" checked))
  end

  it "asks for the vm's name before restoring over it when protection is off" do
    page = protect_page(WebSpec.vm(locked: false), [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain(%(id="restore_mode_in_place" value="in_place" autocomplete="off" data-restore-mode>))
    html.should contain(%(<fieldset class="mb-3" data-restore-over>))
    html.should contain(%(name="typed_name" type="text" autocomplete="off" spellcheck="false" data-confirm-name="web01" data-restore-typed))
    html.should contain(">Over web01</label>")
    html.should_not contain("Turn off protection first")
  end

  it "lists every host but only lets the usable ones be picked" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain(%(<option value="1" selected>local, same as now</option>))
    html.should contain(%(<option value="2">rack</option>))
    html.should contain(%(<option value="3" disabled>spare, offline</option>))
    estimates = html.match!(/data-restore-estimates="([^"]*)"/)[1]
    estimates.should contain("&quot;1&quot;:")
    estimates.should contain("&quot;2&quot;:")
    estimates.should_not contain("&quot;3&quot;:")
  end

  it "shows the download size and a guess for the time" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain("Downloads 1 MB and rebuilds the disk, about 1 min on local. That&#39;s a guess, since no restore has been timed on it yet.")
  end

  it "uses measured rates for the estimate when a tab has them" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    tab = page.backups_tab || raise "no tab"
    page.backups_tab = tab.copy_with(rates: {1_i64 => Presenter::HostRate.new(5_000.0, 4)})
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain("about 2 to 6 min on local. Based on the last 4 restores on it.")
  end

  it "names what the button will do" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain(%(data-restore-submit>Restore as web01-restored</button>))
    html.should contain(%(value="web01-restored"))
    html.should contain(%(data-restore-vm="web01"))
  end

  it "disables the button and explains when restores can't run" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)], ready: false)
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain("Restores can't run until S3 and the backup key are set up.")
    html.should contain(%(data-restore-submit disabled>))
    html.should contain(%(data-restore-ready="0"))
  end

  it "says there is nowhere to restore to when no host is usable" do
    hosts = [Presenter::HostChoice.new(1_i64, "local", "offline")]
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)], hosts: hosts)
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain("No host is online and taking new VMs, so there's nowhere to restore to.")
    html.should_not contain(%(name="host_id"))
    html.should contain(%(data-restore-submit disabled>))
  end

  it "posts to the existing restore route with the csrf token and the return path" do
    page = protect_page(WebSpec.vm, [stored(1_i64, now - 3600)])
    html = aside(WebSpec.render_protect(page, "restore=1"))
    html.should contain(%(method="post" action="/backups/1/restore"))
    html.should contain(%(<input type="hidden" name="_csrf" value="csrf-token-value">))
    html.should contain(%(<input type="hidden" name="return" value="/vms/web01/protect" data-restore-return>))
    html.should contain(%(name="address_mode"))
  end
end

describe "snapshot rows" do
  it "keep the roll back modal and the delete entry" do
    snapshot = Hotdish::HostTypes::SnapshotInfo.new("hd-20261207T160500Z", "", now - 3 * 3600, "running", 3_000_000_000_i64)
    html = WebSpec.render_protect(protect_page(WebSpec.vm(locked: false), [] of Hotdish::Backups::Backup, [snapshot]))
    row = row_html(html, "restore_point_snapshot_hd-20261207T160500Z")
    row.should contain(%(data-bs-target="#modal_revert_hd-20261207T160500Z">Roll back</button>))
    row.should contain(%(data-bs-target="#modal_delete_snapshot_hd-20261207T160500Z"))
    html.should contain(%(id="modal_revert_hd-20261207T160500Z"))
    html.should contain(%(data-confirm-name="web01"))
    html.should contain(%(name="confirm_name"))
  end

  it "disable the roll back and leave out its modal while the vm is protected" do
    snapshot = Hotdish::HostTypes::SnapshotInfo.new("hd-20261207T160500Z", "", now - 3 * 3600, "running", 3_000_000_000_i64)
    html = WebSpec.render_protect(protect_page(WebSpec.vm, [] of Hotdish::Backups::Backup, [snapshot]))
    row_html(html, "restore_point_snapshot_hd-20261207T160500Z").should contain(%(data-bs-target="#modal_revert_hd-20261207T160500Z" disabled>Roll back</button>))
    html.should_not contain(%(id="modal_revert_))
    html.should contain("Protection is on. Turn it off on the Overview tab to roll back or restore over web01.")
  end

  it "mark automatic snapshots" do
    snapshot = Hotdish::HostTypes::SnapshotInfo.new("hd-20261207T160500Z", "Automatic, daily", now - 3 * 3600, "shutoff", 1_048_576_i64)
    page = protect_page(WebSpec.vm, [] of Hotdish::Backups::Backup, [snapshot])
    rows = Hotdish::Web::Presenters::SnapshotsPresenter.rows([snapshot], nil, Set{"hd-20261207T160500Z"})
    page.snapshot_rows = rows
    row_html(WebSpec.render_protect(page), "restore_point_snapshot_hd-20261207T160500Z").should contain(%(<span class="text-break">Automatic, daily</span> <span class="text-body-secondary text-break">automatic, 1 MB on local</span>))
  end
end
