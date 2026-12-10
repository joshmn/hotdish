require "./routes_spec"
require "./chain_spec"

private def chain_flash(reply : RouteSupport::Reply) : String
  cookie = (reply.headers.get?("Set-Cookie") || [] of String).find(&.starts_with?("hotdish_flash=")) || return ""
  URI.decode_www_form(cookie.lchop("hotdish_flash=").split(';').first)
end

describe "backup chains in the panel pages" do
  it "says which backups are full, what the others need and how much a restore downloads" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - 2 * ChainSupport::DAY)
    one = ChainSupport.record(vm_id, now - ChainSupport::DAY, full)
    two = ChainSupport.record(vm_id, now, one)
    items = Hotdish::Web::Presenters::BackupsPresenter.items(vm_id).to_h { |item| {item.backup.not_nil!.id, item} }
    items[full].chain.not_nil!.full.should be_true
    items[full].chain.not_nil!.dependents.should eq(1)
    items[full].deletable?.should be_false
    items[two].deletable?.should be_true
    info = items[two].chain.not_nil!
    info.full.should be_false
    info.earlier.should eq(2)
    info.restore_bytes.should eq([full, one, two].sum { |id| ChainSupport.row(id).size_bytes.not_nil! })
    text = Hotdish::Web::Presenters::BackupsPresenter.needs_text(info)
    text.should start_with("Builds on the full backup from ")
    text.should end_with("and the backup after it.")
    Hotdish::Web::Presenters::BackupsPresenter.needs_text(items[one].chain.not_nil!).should end_with(".")
    Hotdish::Web::Presenters::BackupsPresenter.full_every_text(Hotdish::Backups::Store.schedule(vm_id)).should eq("A full copy every 7 days, with changes only in between.")
    Hotdish::Web::Presenters::BackupsPresenter.full_every_text(Hotdish::Backups::Store.schedule(vm_id).copy_with(full_every_days: 0)).should eq("Every backup is a full copy.")
  end

  it "won't delete a backup that later backups build on" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    full = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY)
    ChainSupport.record(vm_id, Time.utc.to_unix, full)
    reply = RouteSupport.call("POST", "/backups/#{full}/delete", "")
    chain_flash(reply).should contain("1 later backup builds on this one and can't be restored without it")
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup_delete'", as: Int64).should eq(0)
  end

  it "saves the full backup interval from the schedule form, blank meaning the default" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=3&weekday=0&keep_daily=7&keep_weekly=4&drill_interval_days=30&full_every_days=3")
    Hotdish::Backups::Store.schedule(vm_id).full_every_days.should eq(3)
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=3&weekday=0&keep_daily=7&keep_weekly=4&drill_interval_days=30")
    Hotdish::Backups::Store.schedule(vm_id).full_every_days.should eq(3)
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=3&weekday=0&keep_daily=7&keep_weekly=4&drill_interval_days=30&full_every_days=")
    Hotdish::Backups::Store.schedule(vm_id).full_every_days.should be_nil
    reply = RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=3&weekday=0&keep_daily=7&keep_weekly=4&drill_interval_days=30&full_every_days=abc")
    chain_flash(reply).should contain("Full backup interval has to be a number of days")
  end

  it "refuses a schedule number that isn't a number instead of keeping the old one" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=3&weekday=0&keep_daily=7&keep_weekly=4&drill_interval_days=30")
    reply = RouteSupport.call("POST", "/backups/vms/web01/schedule", "frequency=daily&hour=abc&weekday=0&keep_daily=9&keep_weekly=4&drill_interval_days=30")
    chain_flash(reply).should contain("Hour has to be a whole number")
    chain_flash(reply).should_not contain("Schedule saved")
    schedule = Hotdish::Backups::Store.schedule(vm_id)
    schedule.hour.should eq(3)
    schedule.keep_daily.should eq(7)
  end

  it "lists full, parent, what a restore needs and its size in the api" do
    RouteSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    full = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY)
    one = ChainSupport.record(vm_id, Time.utc.to_unix, full)
    reply = RouteSupport.call("GET", "/api/v1/vms/web01/backups", json: true, token: true)
    body = JSON.parse(reply.body)
    rows = body["backups"].as_a.to_h { |row| {row["id"].as_i64, row} }
    rows[full]["full"].as_bool.should be_true
    rows[full]["depends_on"].as_a.should be_empty
    rows[one]["full"].as_bool.should be_false
    rows[one]["parent_id"].as_i64.should eq(full)
    rows[one]["depends_on"].as_a.map(&.as_i64).should eq([full])
    rows[one]["restore_bytes"].as_i64.should eq(ChainSupport.row(full).size_bytes.not_nil! + ChainSupport.row(one).size_bytes.not_nil!)
    body["schedule"]["full_every_days"]?.should be_nil
  end
end
