require "../spec_helper"
require "../../src/hotdish/auth/**"

describe Hotdish::Auth::APITokens do
  it "returns the raw token once and stores only its sha256" do
    raw, token = Hotdish::Auth::APITokens.create("laptop", "full")
    raw.should start_with("hd_")
    raw.size.should eq(46)
    raw.should match(/\Ahd_[A-Za-z0-9_-]{43}\z/)
    token.name.should eq("laptop")
    stored = Hotdish.db.reader.query_one("SELECT token_hash FROM api_tokens WHERE id = ?", token.id, as: String)
    stored.should eq(Digest::SHA256.hexdigest(raw))
    Hotdish::Auth::APITokens.all.first.scope.should eq("full")
  end

  it "refuses a second active token with the same name" do
    Hotdish::Auth::APITokens.create("laptop", "full")
    expect_raises(Hotdish::Auth::ValidationError, /already exists/) { Hotdish::Auth::APITokens.create("Laptop", "read") }
    token = Hotdish::Auth::APITokens.all.first
    Hotdish::Auth::APITokens.revoke(token.id)
    Hotdish::Auth::APITokens.create("laptop", "read").should_not be_nil
  end

  it "authenticates by raw value and carries the scope" do
    raw, _ = Hotdish::Auth::APITokens.create("reader", "read")
    found = Hotdish::Auth::APITokens.authenticate(raw).as(Hotdish::Auth::APITokens::Token)
    found.name.should eq("reader")
    found.read_only?.should be_true
    Hotdish::Auth::APITokens.authenticate(raw + "x").should be_nil
    Hotdish::Auth::APITokens.authenticate("hd_" + "A" * 43).should be_nil
    Hotdish::Auth::APITokens.authenticate("").should be_nil
    Hotdish::Auth::APITokens.authenticate("Bearer " + raw).should be_nil
  end

  it "validates names and scopes" do
    expect_raises(Hotdish::Auth::ValidationError) { Hotdish::Auth::APITokens.create(" ", "read") }
    expect_raises(Hotdish::Auth::ValidationError) { Hotdish::Auth::APITokens.create("x", "admin") }
    expect_raises(Hotdish::Auth::ValidationError) { Hotdish::Auth::APITokens.create("x" * 61, "read") }
  end

  it "updates last_used_at at most once a minute" do
    raw, token = Hotdish::Auth::APITokens.create("ci", "full")
    start = Time.utc
    Hotdish::Auth::APITokens.authenticate(raw, start)
    Hotdish::Auth::APITokens.authenticate(raw, start + 30.seconds)
    Hotdish::Auth::APITokens.find(token.id).as(Hotdish::Auth::APITokens::Token).last_used_at.should eq(start.to_unix)
    Hotdish::Auth::APITokens.authenticate(raw, start + 61.seconds)
    Hotdish::Auth::APITokens.find(token.id).as(Hotdish::Auth::APITokens::Token).last_used_at.should eq(start.to_unix + 61)
  end

  it "stops working once revoked and audits both events" do
    raw, token = Hotdish::Auth::APITokens.create("ci", "full", Hotdish::Audit::Actor.new("admin", "10.0.0.1"))
    Hotdish::Auth::APITokens.revoke(token.id, Hotdish::Audit::Actor.new("admin")).should be_true
    Hotdish::Auth::APITokens.authenticate(raw).should be_nil
    Hotdish::Auth::APITokens.revoke(token.id).should be_false
    Hotdish::Auth::APITokens.revoke(9999).should be_false
    Hotdish::Auth::APITokens.find(token.id).as(Hotdish::Auth::APITokens::Token).revoked?.should be_true
    actions = Hotdish.db.reader.query_all("SELECT action FROM audit_log ORDER BY id", as: String)
    actions.should eq(["token.create", "token.revoke"])
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE details LIKE ?", "%#{raw}%", as: Int64).should eq(0)
  end
end
