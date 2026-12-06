require "../spec_helper"
require "../../src/hotdish/auth/**"

Hotdish::Auth.bcrypt_cost = 4

def make_user : Int64
  Hotdish::Auth.create_user("admin", "correct horse battery")
end

describe Hotdish::Auth::Sessions do
  it "stores only the sha256 of the token" do
    id = make_user
    token, session_id = Hotdish::Auth::Sessions.create(id, "10.0.0.1", "curl")
    token.size.should eq(43)
    stored = Hotdish.db.reader.query_one("SELECT token_hash FROM sessions WHERE id = ?", session_id, as: String)
    stored.should eq(Digest::SHA256.hexdigest(token))
    stored.should_not eq(token)
    session = Hotdish::Auth::Sessions.find(token).as(Hotdish::Auth::Sessions::Session)
    session.user_id.should eq(id)
    session.username.should eq("admin")
    session.totp_verified.should be_false
    session.csrf_token.size.should eq(43)
    session.csrf_token.should_not eq(token)
    session.source_ip.should eq("10.0.0.1")
  end

  it "does not find unknown tokens" do
    make_user
    Hotdish::Auth::Sessions.find("nope").should be_nil
  end

  it "expires after twelve idle hours" do
    id = make_user
    start = Time.utc
    token, _ = Hotdish::Auth::Sessions.create(id, now: start)
    Hotdish::Auth::Sessions.find(token, start + 11.hours).should_not be_nil
    Hotdish::Auth::Sessions.find(token, start + 22.hours).should_not be_nil
    Hotdish::Auth::Sessions.find(token, start + 34.hours + 1.second).should be_nil
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
  end

  it "expires after seven days even when it stays active" do
    id = make_user
    start = Time.utc
    token, _ = Hotdish::Auth::Sessions.create(id, now: start)
    (1..16).each { |step| Hotdish::Auth::Sessions.find(token, start + (step * 10).hours).should_not be_nil }
    Hotdish::Auth::Sessions.find(token, start + 7.days + 1.minute).should be_nil
  end

  it "keeps a remembered session through long idle gaps for thirty days" do
    id = make_user
    start = Time.utc
    token, session_id = Hotdish::Auth::Sessions.create(id, remember: true, now: start)
    Hotdish::Auth::Sessions.expires_at(session_id).should eq(Time.unix((start + 30.days).to_unix))
    Hotdish::Auth::Sessions.find(token, start + 3.days).as(Hotdish::Auth::Sessions::Session).remember.should be_true
    Hotdish::Auth::Sessions.find(token, start + 20.days).should_not be_nil
    Hotdish::Auth::Sessions.find(token, start + 30.days + 1.minute).should be_nil
  end

  it "purges idle sessions but keeps remembered ones" do
    id = make_user
    start = Time.utc
    plain, _ = Hotdish::Auth::Sessions.create(id, now: start)
    kept, _ = Hotdish::Auth::Sessions.create(id, remember: true, now: start)
    Hotdish::Auth::Sessions.purge_expired(start + 2.days)
    Hotdish::Auth::Sessions.count_for(id).should eq(1)
    Hotdish::Auth::Sessions.find(kept, start + 2.days).should_not be_nil
    Hotdish::Auth::Sessions.find(plain, start + 2.days).should be_nil
    Hotdish::Auth::Sessions.purge_expired(start + 31.days)
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
  end

  it "touches last_seen at most once a minute" do
    id = make_user
    start = Time.utc
    token, session_id = Hotdish::Auth::Sessions.create(id, now: start)
    Hotdish::Auth::Sessions.find(token, start + 30.seconds)
    Hotdish.db.reader.query_one("SELECT last_seen_at FROM sessions WHERE id = ?", session_id, as: Int64).should eq(start.to_unix)
    Hotdish::Auth::Sessions.find(token, start + 61.seconds)
    Hotdish.db.reader.query_one("SELECT last_seen_at FROM sessions WHERE id = ?", session_id, as: Int64).should eq(start.to_unix + 61)
  end

  it "deletes on logout" do
    id = make_user
    token, _ = Hotdish::Auth::Sessions.create(id)
    Hotdish::Auth::Sessions.destroy(token)
    Hotdish::Auth::Sessions.find(token).should be_nil
  end

  it "rotates the token and csrf token when two factor passes" do
    id = make_user
    token, session_id = Hotdish::Auth::Sessions.create(id)
    before = Hotdish::Auth::Sessions.find(token).as(Hotdish::Auth::Sessions::Session)
    fresh = Hotdish::Auth::Sessions.verify_totp(session_id)
    fresh.should_not eq(token)
    Hotdish::Auth::Sessions.find(token).should be_nil
    after = Hotdish::Auth::Sessions.find(fresh).as(Hotdish::Auth::Sessions::Session)
    after.totp_verified.should be_true
    after.csrf_token.should_not eq(before.csrf_token)
  end

  it "purges expired rows" do
    id = make_user
    start = Time.utc - 8.days
    Hotdish::Auth::Sessions.create(id, now: start)
    Hotdish::Auth::Sessions.create(id)
    Hotdish::Auth::Sessions.purge_expired
    Hotdish::Auth::Sessions.count_for(id).should eq(1)
  end
end

describe Hotdish::Auth::CookieSigner do
  it "round trips and rejects tampering" do
    signed = Hotdish::Auth::CookieSigner.sign("abc123")
    Hotdish::Auth::CookieSigner.verify(signed).should eq("abc123")
    Hotdish::Auth::CookieSigner.verify("abc124" + signed[6..]).should be_nil
    Hotdish::Auth::CookieSigner.verify(signed[0..-2] + (signed[-1] == 'a' ? "b" : "a")).should be_nil
    Hotdish::Auth::CookieSigner.verify("nodots").should be_nil
    Hotdish::Auth::CookieSigner.verify("abc123.").should be_nil
  end

  it "keeps one memoized key and stores it encrypted" do
    Hotdish::Auth::CookieSigner.reset_cache
    first = Hotdish::Auth::CookieSigner.key
    Hotdish::Auth::CookieSigner.key.should eq(first)
    Hotdish::Settings.secret(Hotdish::Auth::CookieSigner::KEY_NAME).should eq(first.hexstring)
    stored = Hotdish.db.reader.query_one("SELECT value FROM settings WHERE key = ?", Hotdish::Auth::CookieSigner::KEY_NAME, as: String)
    stored.should start_with("v1:")
    stored.should_not contain(first.hexstring)
    Hotdish::Auth::CookieSigner.reset_cache
    Hotdish::Auth::CookieSigner.key.should eq(first)
  end
end

describe Hotdish::Auth::Lockout do
  it "locks one source ip after five failures inside ten minutes" do
    start = Time.utc
    4.times { Hotdish::Auth::Lockout.record("admin", false, "10.0.0.1", start) }
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.1", start).should be_false
    Hotdish::Auth::Lockout.record("admin", false, "10.0.0.1", start)
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.1", start).should be_true
    Hotdish::Auth::Lockout.locked?("ADMIN ", "10.0.0.1", start + 5.minutes).should be_true
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.1", start + 10.minutes + 1.second).should be_false
  end

  it "does not lock other source ips out" do
    start = Time.utc
    5.times { Hotdish::Auth::Lockout.record("admin", false, "10.0.0.1", start) }
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.2", start).should be_false
    Hotdish::Auth::Lockout.locked?("admin", nil, start).should be_false
  end

  it "has a higher ceiling per username across all addresses" do
    start = Time.utc
    49.times { |index| Hotdish::Auth::Lockout.record("admin", false, "10.1.#{index // 4}.#{index % 4}", start) }
    Hotdish::Auth::Lockout.locked?("admin", "10.9.9.9", start).should be_false
    Hotdish::Auth::Lockout.record("admin", false, "10.8.8.8", start)
    Hotdish::Auth::Lockout.locked?("admin", "10.9.9.9", start).should be_true
  end

  it "ignores successes and other usernames" do
    start = Time.utc
    10.times { Hotdish::Auth::Lockout.record("admin", true, "10.0.0.1", start) }
    5.times { Hotdish::Auth::Lockout.record("someone", false, "10.0.0.1", start) }
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.1", start).should be_false
    Hotdish::Auth::Lockout.locked?("someone", "10.0.0.1", start).should be_true
  end

  it "only counts failures inside the window" do
    start = Time.utc
    3.times { Hotdish::Auth::Lockout.record("admin", false, nil, start - 11.minutes) }
    2.times { Hotdish::Auth::Lockout.record("admin", false, nil, start) }
    Hotdish::Auth::Lockout.failures("admin", start).should eq(2)
    Hotdish::Auth::Lockout.locked?("admin", nil, start).should be_false
  end

  it "classifies failures so only the first and the lock are audited" do
    start = Time.utc
    kinds = 6.times.map { Hotdish::Auth::Lockout.record_failure("admin", "10.0.0.1", start) }.to_a
    kinds.should eq([
      Hotdish::Auth::Lockout::Failure::First,
      Hotdish::Auth::Lockout::Failure::Repeat,
      Hotdish::Auth::Lockout::Failure::Repeat,
      Hotdish::Auth::Lockout::Failure::Repeat,
      Hotdish::Auth::Lockout::Failure::Locked,
      Hotdish::Auth::Lockout::Failure::Repeat,
    ])
  end

  it "clears failures but keeps other usernames" do
    5.times { Hotdish::Auth::Lockout.record("admin", false, "10.0.0.1") }
    Hotdish::Auth::Lockout.record("other", false, "10.0.0.1")
    Hotdish::Auth::Lockout.clear("Admin")
    Hotdish::Auth::Lockout.locked?("admin", "10.0.0.1").should be_false
    Hotdish::Auth::Lockout.failures("other").should eq(1)
  end

  it "purges old attempts" do
    Hotdish::Auth::Lockout.record("admin", false, nil, Time.utc - 2.days)
    Hotdish::Auth::Lockout.record("admin", false, nil)
    Hotdish::Auth::Lockout.purge
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM login_attempts", as: Int64).should eq(1)
  end
end

describe Hotdish::Auth::RateLimiter do
  it "allows a burst, then refills over time" do
    limiter = Hotdish::Auth::RateLimiter.new(5.0, 5.0)
    start = Time.instant
    5.times { limiter.take?(start).should be_true }
    limiter.take?(start).should be_false
    limiter.take?(start + 200.milliseconds).should be_true
    limiter.take?(start + 200.milliseconds).should be_false
    limiter.take?(start + 10.seconds).should be_true
  end
end

describe "session revocation hook" do
  it "reports every revoked session" do
    id = make_user
    revoked = [] of Int64
    Hotdish::Auth::Sessions.on_revoke = ->(session_id : Int64) { revoked << session_id; nil }
    begin
      token, first = Hotdish::Auth::Sessions.create(id)
      _, second = Hotdish::Auth::Sessions.create(id)
      _, third = Hotdish::Auth::Sessions.create(id)
      Hotdish::Auth::Sessions.destroy(token)
      Hotdish::Auth::Sessions.destroy_for_user(id, except: third)
      revoked.should eq([first, second])
      _, expired = Hotdish::Auth::Sessions.create(id, now: Time.utc - 8.days)
      Hotdish::Auth::Sessions.purge_expired
      revoked.should contain(expired)
      revoked.should_not contain(third)
    ensure
      Hotdish::Auth::Sessions.on_revoke = nil
    end
  end

  it "rotates tokens without changing the session" do
    id = make_user
    token, session_id = Hotdish::Auth::Sessions.create(id)
    fresh = Hotdish::Auth::Sessions.rotate(session_id)
    Hotdish::Auth::Sessions.find(token).should be_nil
    Hotdish::Auth::Sessions.find(fresh).as(Hotdish::Auth::Sessions::Session).id.should eq(session_id)
  end
end
