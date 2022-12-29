require "../spec_helper"
require "../../src/hotdish/realtime/recordings"

private def file_of(row : Hotdish::Realtime::Recordings::Row) : String
  row.recording_path || raise "no recording path"
end

describe Hotdish::Realtime::Recordings do
  before_each do
    Hotdish::Paths.root = SpecSupport.tmpdir
  end

  it "creates a row with a recording path under the recordings directory" do
    row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    row.recording_path.should eq(File.join(Hotdish::Paths.recordings, "#{row.id}.cast"))
    row.ended_at.should be_nil
    Hotdish::Realtime::Recordings.set_mode(row.id, "serial")
    Hotdish::Realtime::Recordings.finish(row.id)
    found = Hotdish::Realtime::Recordings.find!(row.id)
    found.mode.should eq("serial")
    found.ended_at.should_not be_nil
  end

  it "only serves a cast file that exists for a recorded session" do
    row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    Hotdish::Realtime::Recordings.cast_file(row.id).should be_nil
    File.write(file_of(row), "{}\n")
    Hotdish::Realtime::Recordings.cast_file(row.id).should eq(row.recording_path)
    Hotdish::Realtime::Recordings.cast_file(row.id + 100).should be_nil
    vnc = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "vnc", false)
    Hotdish::Realtime::Recordings.cast_file(vnc.id).should be_nil
  end

  it "prunes recordings older than the retention window" do
    old = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    fresh = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    File.write(file_of(old), "{}\n")
    File.write(file_of(fresh), "{}\n")
    ancient = (Time.utc - 45.days).to_unix
    Hotdish.db.writer.exec("UPDATE terminal_sessions SET started_at = ? WHERE id = ?", ancient, old.id)
    Hotdish::Realtime::Recordings.prune(days: 30).should eq(1)
    File.exists?(file_of(old)).should be_false
    File.exists?(file_of(fresh)).should be_true
    Hotdish::Realtime::Recordings.find!(old.id).recording_path.should be_nil
    Hotdish::Realtime::Recordings.find!(fresh.id).recording_path.should_not be_nil
  end

  it "uses the configured retention setting" do
    row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    File.write(file_of(row), "{}\n")
    Hotdish.db.writer.exec("UPDATE terminal_sessions SET started_at = ? WHERE id = ?", (Time.utc - 10.days).to_unix, row.id)
    Hotdish::Realtime::Recordings.prune.should eq(0)
    Hotdish::Settings.set("terminal.recording_retention_days", "7")
    Hotdish::Realtime::Recordings.prune.should eq(1)
  end

  it "keeps everything when retention is zero" do
    row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
    File.write(file_of(row), "{}\n")
    Hotdish.db.writer.exec("UPDATE terminal_sessions SET started_at = ? WHERE id = ?", (Time.utc - 400.days).to_unix, row.id)
    Hotdish::Realtime::Recordings.prune(days: 0).should eq(0)
    File.exists?(file_of(row)).should be_true
  end

  it "removes stale orphan files that have no row" do
    Dir.mkdir_p(Hotdish::Paths.recordings)
    orphan = File.join(Hotdish::Paths.recordings, "9999.cast")
    File.write(orphan, "{}\n")
    File.touch(orphan, Time.utc - 60.days)
    Hotdish::Realtime::Recordings.prune(days: 30).should eq(1)
    File.exists?(orphan).should be_false
  end
end
