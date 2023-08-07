require "./remote_helper"

def csr_for(name : String = "agent") : String
  Hotdish::Remote::PKI.generate_csr(File.join(SpecSupport.tmpdir, "#{name}.key"), name)
end

describe Hotdish::Remote::Enrollment do
  before_each do
    SpecSupport.remote_paths
    SpecSupport.real_shell
  end

  it "makes a token of random plus the CA fingerprint and stores only its hash" do
    token = Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system)
    random, fingerprint = Hotdish::Remote::Enrollment.parse(token).not_nil!
    random.size.should be > 20
    fingerprint.should eq(Hotdish::Remote::PKI.ca_fingerprint)
    stored = Hotdish.db.reader.query_one("SELECT token_hash FROM enrollment_tokens", as: String)
    stored.should eq(Hotdish::Remote::Enrollment.hash(token))
    stored.should_not contain(random)
  end

  it "expires after one hour" do
    now = Time.utc
    token = Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system, now)
    expect_raises(Hotdish::Remote::EnrollmentError, /expired/) do
      Hotdish::Remote::Enrollment.redeem(token, csr_for, now + 61.minutes)
    end
    result = Hotdish::Remote::Enrollment.redeem(token, csr_for, now + 59.minutes)
    result.host_name.should eq("rack")
  end

  it "works once, signs the CSR and records the host with its fingerprint" do
    token = Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system)
    result = Hotdish::Remote::Enrollment.redeem(token, csr_for)
    row = Hotdish.db.reader.query_one("SELECT kind, cert_fingerprint, status FROM hosts WHERE id = ?", result.host_id, as: {String, String, String})
    row[0].should eq("remote")
    row[1].should eq(Hotdish::Remote::PKI.fingerprint(result.certificate))
    row[2].should eq("offline")
    result.ca.should eq(Hotdish::Remote::PKI.ca_pem)
    expect_raises(Hotdish::Remote::EnrollmentError, /already been used/) { Hotdish::Remote::Enrollment.redeem(token, csr_for) }
  end

  it "lets a second token re-enroll the same host and replace its certificate" do
    first = Hotdish::Remote::Enrollment.redeem(Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system), csr_for("one"))
    second = Hotdish::Remote::Enrollment.redeem(Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system), csr_for("two"))
    second.host_id.should eq(first.host_id)
    Hotdish.db.reader.query_one("SELECT cert_fingerprint FROM hosts WHERE id = ?", first.host_id, as: String).should eq(Hotdish::Remote::PKI.fingerprint(second.certificate))
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE kind = 'remote'", as: Int64).should eq(1)
  end

  it "rejects tampered tokens and a bad CSR without burning the token" do
    token = Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system)
    expect_raises(Hotdish::Remote::EnrollmentError) { Hotdish::Remote::Enrollment.redeem(token + "x", csr_for) }
    expect_raises(Hotdish::Remote::EnrollmentError) { Hotdish::Remote::Enrollment.redeem("garbage", csr_for) }
    expect_raises(Hotdish::Remote::EnrollmentError, /couldn't sign/) { Hotdish::Remote::Enrollment.redeem(token, "not a csr") }
    Hotdish::Remote::Enrollment.redeem(token, csr_for).host_name.should eq("rack")
  end

  it "refuses bad names and the local host" do
    expect_raises(Hotdish::Remote::EnrollmentError) { Hotdish::Remote::Enrollment.create_token("bad name!", Hotdish::Audit::Actor.system) }
    expect_raises(Hotdish::Remote::EnrollmentError, /local/) { Hotdish::Remote::Enrollment.create_token("local", Hotdish::Audit::Actor.system) }
  end

  it "writes an audit entry for token creation" do
    Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.new("josh"))
    Hotdish.db.reader.query_one("SELECT actor FROM audit_log WHERE action = 'host.enroll_token'", as: String).should eq("josh")
  end
end
