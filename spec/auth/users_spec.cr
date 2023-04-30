require "../spec_helper"
require "../../src/hotdish/auth/**"

Hotdish::Auth.bcrypt_cost = 4
Hotdish::Auth::RecoveryCodes.cost = 4

describe Hotdish::Auth do
  it "creates users with a bcrypt hash and normalizes the username" do
    id = Hotdish::Auth.create_user("  Admin ", "correct horse battery")
    user = Hotdish::Auth.find_user("ADMIN").as(Hotdish::Auth::User)
    user.id.should eq(id)
    user.username.should eq("admin")
    user.password_hash.should start_with("$2")
    user.password_hash.should_not contain("correct horse")
    Hotdish::Auth.user_count.should eq(1)
  end

  it "rejects duplicate usernames, bad usernames and weak passwords" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    expect_raises(Hotdish::Auth::ValidationError, /taken/) { Hotdish::Auth.create_user("ADMIN", "another long password") }
    expect_raises(Hotdish::Auth::ValidationError) { Hotdish::Auth.create_user("a b", "another long password") }
    expect_raises(Hotdish::Auth::ValidationError, /at least/) { Hotdish::Auth.create_user("other", "short") }
    expect_raises(Hotdish::Auth::ValidationError, /longer than/) { Hotdish::Auth.create_user("other", "x" * 73) }
  end

  it "authenticates only with the right password" do
    Hotdish::Auth.create_user("admin", "correct horse battery")
    Hotdish::Auth.authenticate("admin", "correct horse battery").should_not be_nil
    Hotdish::Auth.authenticate("Admin", "correct horse battery").should_not be_nil
    Hotdish::Auth.authenticate("admin", "wrong horse battery").should be_nil
    Hotdish::Auth.authenticate("nobody", "correct horse battery").should be_nil
    Hotdish::Auth.authenticate("admin", "").should be_nil
    Hotdish::Auth.authenticate("admin", "x" * 200).should be_nil
  end

  it "changes passwords and signs out other sessions" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    _, keep = Hotdish::Auth::Sessions.create(id)
    Hotdish::Auth::Sessions.create(id)
    Hotdish::Auth.set_password("admin", "a brand new password", keep_session_id: keep)
    Hotdish::Auth.authenticate("admin", "correct horse battery").should be_nil
    Hotdish::Auth.authenticate("admin", "a brand new password").should_not be_nil
    Hotdish::Auth::Sessions.count_for(id).should eq(1)
    Hotdish::Auth.set_password("admin", "yet another password")
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
    expect_raises(Hotdish::Auth::Error) { Hotdish::Auth.set_password("ghost", "yet another password") }
  end
end

def two_factor_user : {Int64, Int64}
  id = Hotdish::Auth.create_user("admin", "correct horse battery")
  _, session_id = Hotdish::Auth::Sessions.create(id)
  {id, session_id}
end

describe Hotdish::Auth::TwoFactor do
  it "binds the pending secret to one session and keeps it encrypted" do
    id, first = two_factor_user
    _, second = Hotdish::Auth::Sessions.create(id)
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, first)
    Hotdish::Auth::TwoFactor.begin_setup(id, first).should eq(secret)
    other = Hotdish::Auth::TwoFactor.begin_setup(id, second)
    other.should_not eq(secret)
    Hotdish::Auth::TwoFactor.pending_secret(id, first).should eq(secret)
    stored = Hotdish.db.reader.query_one("SELECT pending_totp_secret FROM sessions WHERE id = ?", first, as: String)
    stored.should_not contain(secret)
    Hotdish.db.reader.query_one("SELECT totp_secret FROM users WHERE id = ?", id, as: String?).should be_nil
    Hotdish::Auth::TwoFactor.enabled?(id).should be_false
  end

  it "does not let another session capture an enrollment" do
    id, victim = two_factor_user
    _, attacker = Hotdish::Auth::Sessions.create(id)
    victim_secret = Hotdish::Auth::TwoFactor.begin_setup(id, victim)
    attacker_secret = Hotdish::Auth::TwoFactor.begin_setup(id, attacker)
    now = Time.utc
    Hotdish::Auth::TwoFactor.confirm_setup(id, attacker, Hotdish::Auth::TOTP.code_at(victim_secret, now), now).should be_false
    Hotdish::Auth::TwoFactor.enabled?(id).should be_false
    Hotdish::Auth::TwoFactor.confirm_setup(id, victim, Hotdish::Auth::TOTP.code_at(victim_secret, now), now).should be_true
    Hotdish::Auth::TwoFactor.verify(id, Hotdish::Auth::TOTP.code_at(attacker_secret, now + 30.seconds), now + 30.seconds).should be_false
    Hotdish::Auth::TwoFactor.pending_secret(id, attacker).should be_nil
  end

  it "enables after one good code and then refuses to replay it" do
    id, session_id = two_factor_user
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    now = Time.utc
    code = Hotdish::Auth::TOTP.code_at(secret, now)
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, "000000", now).should be_false
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, code, now).should be_true
    Hotdish::Auth::TwoFactor.enabled?(id).should be_true
    Hotdish::Auth::TwoFactor.verify(id, code, now).should be_false
    expect_raises(Hotdish::Auth::Error) { Hotdish::Auth::TwoFactor.begin_setup(id, session_id) }
  end

  it "accepts the next step once and rejects an older step afterwards" do
    id, session_id = two_factor_user
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    now = Time.utc
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, Hotdish::Auth::TOTP.code_at(secret, now), now).should be_true
    later = now + 30.seconds
    next_code = Hotdish::Auth::TOTP.code_at(secret, later)
    Hotdish::Auth::TwoFactor.verify(id, next_code, later).should be_true
    Hotdish::Auth::TwoFactor.verify(id, next_code, later).should be_false
    Hotdish::Auth::TwoFactor.verify(id, Hotdish::Auth::TOTP.code_at(secret, now), later).should be_false
  end

  it "does not verify before setup is confirmed" do
    id, session_id = two_factor_user
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    Hotdish::Auth::TwoFactor.verify(id, Hotdish::Auth::TOTP.code_at(secret), Time.utc).should be_false
  end

  it "resets everything" do
    id, session_id = two_factor_user
    secret = Hotdish::Auth::TwoFactor.begin_setup(id, session_id)
    Hotdish::Auth::TwoFactor.confirm_setup(id, session_id, Hotdish::Auth::TOTP.code_at(secret), Time.utc)
    Hotdish::Auth::RecoveryCodes.generate(id)
    Hotdish::Auth::Sessions.create(id)
    Hotdish::Auth::TwoFactor.reset(id)
    Hotdish::Auth::TwoFactor.enabled?(id).should be_false
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(0)
    Hotdish::Auth::Sessions.count_for(id).should eq(0)
  end
end

describe Hotdish::Auth::RecoveryCodes do
  it "makes ten distinct codes and stores only bcrypt hashes" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    codes = Hotdish::Auth::RecoveryCodes.generate(id)
    codes.size.should eq(10)
    codes.uniq.size.should eq(10)
    codes.each { |code| code.should match(/\A[0-9a-f]{5}-[0-9a-f]{5}\z/) }
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(10)
    hashes = Hotdish.db.reader.query_all("SELECT code_hash FROM recovery_codes", as: String)
    hashes.size.should eq(10)
    hashes.each { |hash| hash.should start_with("$2") }
    codes.each { |code| hashes.none?(&.includes?(code.delete('-'))).should be_true }
  end

  it "accepts each code exactly once" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    codes = Hotdish::Auth::RecoveryCodes.generate(id)
    Hotdish::Auth::RecoveryCodes.consume(id, codes[3]).should be_true
    Hotdish::Auth::RecoveryCodes.consume(id, codes[3]).should be_false
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(9)
    Hotdish::Auth::RecoveryCodes.consume(id, codes[4].delete('-').upcase).should be_true
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(8)
  end

  it "rejects junk and codes that belong to someone else" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    other = Hotdish::Auth.create_user("other", "correct horse battery")
    codes = Hotdish::Auth::RecoveryCodes.generate(id)
    Hotdish::Auth::RecoveryCodes.consume(id, "").should be_false
    Hotdish::Auth::RecoveryCodes.consume(id, "not-a-code").should be_false
    Hotdish::Auth::RecoveryCodes.consume(id, "00000-00000").should be_false
    Hotdish::Auth::RecoveryCodes.consume(other, codes[0]).should be_false
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(10)
  end

  it "replaces the old set when regenerated" do
    id = Hotdish::Auth.create_user("admin", "correct horse battery")
    old = Hotdish::Auth::RecoveryCodes.generate(id)
    fresh = Hotdish::Auth::RecoveryCodes.generate(id)
    Hotdish::Auth::RecoveryCodes.remaining(id).should eq(10)
    Hotdish::Auth::RecoveryCodes.consume(id, old[0]).should be_false
    Hotdish::Auth::RecoveryCodes.consume(id, fresh[0]).should be_true
  end

  it "tells recovery codes from totp codes" do
    Hotdish::Auth::RecoveryCodes.looks_like_code?("a1b2c-3d4e5").should be_true
    Hotdish::Auth::RecoveryCodes.looks_like_code?("123456").should be_false
  end
end
