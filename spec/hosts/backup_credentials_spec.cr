require "../spec_helper"

private alias BackupCredentials = Hotdish::Hosts::BackupCredentials

private def credentials_host : Int64
  Hotdish.db.writer.exec("INSERT INTO hosts (name, kind, status) VALUES ('rack', 'remote', 'offline')").last_insert_id
end

describe BackupCredentials do
  it "encrypts credentials, preserves them when only the prefix changes, and clears the override" do
    id = credentials_host
    actor = Hotdish::Audit::Actor.system
    BackupCredentials.save(id, " access ", " secret ", " /initial/ ", false, actor).keys?.should be_true
    access, secret, prefix = Hotdish.db.reader.query_one("SELECT s3_access_key, s3_secret_key, s3_prefix FROM hosts WHERE id = ?", id, as: {String, String, String})
    access.should_not eq("access")
    secret.should_not eq("secret")
    Hotdish.secret_box.decrypt(access).should eq("access")
    Hotdish.secret_box.decrypt(secret).should eq("secret")
    prefix.should eq("initial")

    BackupCredentials.save(id, "", "", " /changed/ ", false, actor).prefix?.should be_true
    Hotdish.db.reader.query_one("SELECT s3_access_key, s3_secret_key, s3_prefix FROM hosts WHERE id = ?", id, as: {String, String, String}).should eq({access, secret, "changed"})

    BackupCredentials.save(id, "", "", "", true, actor).cleared?.should be_true
    Hotdish.db.reader.query_one("SELECT s3_access_key, s3_secret_key, s3_prefix FROM hosts WHERE id = ?", id, as: {String?, String?, String?}).should eq({nil, nil, nil})
    Hotdish.db.reader.query_all("SELECT action FROM audit_log WHERE action LIKE 'host.s3_%' ORDER BY id", as: String).should eq(["host.s3_set", "host.s3_set", "host.s3_cleared"])
  end

  it "rejects an incomplete credential pair without changing the stored override" do
    id = credentials_host
    expect_raises(BackupCredentials::Invalid, "Enter both the access key and the secret key.") do
      BackupCredentials.save(id, "access", "", "prefix", false, Hotdish::Audit::Actor.system)
    end
    Hotdish.db.reader.query_one("SELECT s3_access_key, s3_prefix FROM hosts WHERE id = ?", id, as: {String?, String?}).should eq({nil, nil})
  end

  it "keeps the local host on the panel's credentials" do
    expect_raises(BackupCredentials::Invalid, /local host uses the panel/) do
      BackupCredentials.save(1_i64, "access", "secret", "prefix", false, Hotdish::Audit::Actor.system)
    end
  end
end
