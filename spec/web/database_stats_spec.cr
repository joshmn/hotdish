require "./support/http"

private def stats : Hotdish::Web::Presenters::DatabaseStats
  Hotdish::Web::Presenters::DatabaseStats.read
end

describe Hotdish::Web::Presenters::DatabaseStats do
  before_each do
    WebHttp.setup
  end

  it "reads the size, log and version from the live database" do
    found = stats
    found.size.should be > 0
    found.wal.should eq(File.size("#{Hotdish.db.path}-wal"))
    found.version.should match(/\A3\.\d+/)
  end

  it "counts deleted data as reusable space" do
    Hotdish.db.writer.exec("CREATE TABLE filler (body BLOB)")
    Hotdish.db.writer.exec("INSERT INTO filler VALUES (zeroblob(1048576))")
    before = stats.reusable
    Hotdish.db.writer.exec("DELETE FROM filler")
    (stats.reusable - before).should be >= 1_000_000
  end

  it "uses the newest local copy when there's no bucket" do
    stats.backed_up_at.should be_nil
    Dir.mkdir_p(Hotdish::Paths.database_backups)
    times = [Time.utc(2026, 1, 1, 2, 0, 0), Time.utc(2026, 1, 2, 2, 0, 0)]
    times.each { |time| File.write(File.join(Hotdish::Paths.database_backups, Hotdish::Backups::Naming.db_local_name(time)), "") }
    stats.backed_up_at.should eq(times.last.to_unix)
  end

  it "shows up on the dashboard" do
    html = WebBrowser.session.get("/").body
    html.should contain("Panel database")
    html.should contain("Write-ahead log")
    html.should contain(stats.version)
    File.write(ENV["DUMP"], html) if ENV["DUMP"]?
  end
end
