require "../spec_helper"
require "../../src/hotdish/realtime/access"
require "../../src/hotdish/realtime/liveness"

private def user(verified : Bool = true, token : String? = nil, scope : String = "full", session : Int64? = 1_i64) : Hotdish::Web::CurrentUser
  Hotdish::Web::CurrentUser.new(1_i64, "josh", session, "csrf", verified, token, scope)
end

describe Hotdish::Realtime::Access do
  describe ".socket" do
    it "refuses unauthenticated upgrades" do
      Hotdish::Realtime::Access.socket(nil, true, false).should eq("not signed in")
    end

    it "refuses sessions that have not passed two factor" do
      Hotdish::Realtime::Access.socket(user(verified: false), true, false).should eq("two-factor verification required")
    end

    it "refuses cross origin upgrades" do
      Hotdish::Realtime::Access.socket(user, false, false).should eq("origin doesn't match the panel")
    end

    it "refuses read scope tokens on writable sockets only" do
      reader = user(token: "ci", scope: "read", session: nil)
      Hotdish::Realtime::Access.socket(reader, true, true).should eq("this token is read only, so it can't make changes")
      Hotdish::Realtime::Access.socket(reader, true, false).should be_nil
    end

    it "lets a verified same origin session through" do
      Hotdish::Realtime::Access.socket(user, true, true).should be_nil
    end

    it "lets full scope tokens through without a totp flag" do
      Hotdish::Realtime::Access.socket(user(verified: false, token: "ci", session: nil), true, true).should be_nil
    end
  end

  describe ".recording" do
    before_each do
      Hotdish::Paths.root = SpecSupport.tmpdir
    end

    it "requires a user" do
      Hotdish::Realtime::Access.recording(nil, "1").status.should eq(401)
    end

    it "refuses api tokens" do
      found = Hotdish::Realtime::Access.recording(user(token: "ci", session: nil), "1")
      found.status.should eq(403)
      found = Hotdish::Realtime::Access.recording(user(token: "ci", scope: "read", session: nil), "1.cast")
      found.status.should eq(403)
    end

    it "refuses sessions without two factor" do
      Hotdish::Realtime::Access.recording(user(verified: false), "1").status.should eq(403)
    end

    it "returns 404 for ids that are not numbers or do not exist" do
      ["abc", "../etc/passwd", "1.2", ".cast", "999", "999.cast"].each do |raw|
        Hotdish::Realtime::Access.recording(user, raw).status.should eq(404)
      end
    end

    it "returns 404 when the row exists but the file is gone or was never recorded" do
      row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
      Hotdish::Realtime::Access.recording(user, row.id.to_s).status.should eq(404)
      vnc = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "vnc", false)
      Hotdish::Realtime::Access.recording(user, vnc.id.to_s).status.should eq(404)
    end

    it "serves the player for a plain id and the download for .cast" do
      row = Hotdish::Realtime::Recordings.begin_session("web01", "josh", "ssh", true)
      File.write(row.recording_path || "", "{}\n")
      page = Hotdish::Realtime::Access.recording(user, row.id.to_s)
      page.status.should eq(200)
      page.download.should be_false
      page.path.should eq(row.recording_path)
      file = Hotdish::Realtime::Access.recording(user, "#{row.id}.cast")
      file.status.should eq(200)
      file.download.should be_true
    end
  end
end

describe Hotdish::Realtime::Liveness do
  it "tracks whether a web session row still exists and is unexpired" do
    Hotdish.db.writer.exec("INSERT INTO users (id, username, password_hash) VALUES (1, 'josh', 'x')")
    Hotdish.db.writer.exec("INSERT INTO sessions (id, token_hash, user_id, csrf_token, totp_verified, expires_at) VALUES (5, 'h5', 1, 'c', 1, ?)", Time.utc.to_unix + 3600)
    alive = Hotdish::Realtime::Liveness.for(5_i64, nil)
    alive.call.should be_true
    Hotdish.db.writer.exec("UPDATE sessions SET expires_at = ? WHERE id = 5", Time.utc.to_unix - 1)
    alive.call.should be_false
    Hotdish.db.writer.exec("UPDATE sessions SET expires_at = ? WHERE id = 5", Time.utc.to_unix + 3600)
    alive.call.should be_true
    Hotdish.db.writer.exec("DELETE FROM sessions WHERE id = 5")
    alive.call.should be_false
  end

  it "tracks whether an api token is revoked" do
    Hotdish.db.writer.exec("INSERT INTO api_tokens (id, name, token_hash, scope) VALUES (1, 'ci', 'th', 'full')")
    alive = Hotdish::Realtime::Liveness.for(nil, "ci")
    alive.call.should be_true
    Hotdish.db.writer.exec("UPDATE api_tokens SET revoked_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = 1")
    alive.call.should be_false
  end

  it "treats a caller with neither as gone" do
    Hotdish::Realtime::Liveness.for(nil, nil).call.should be_false
  end
end
