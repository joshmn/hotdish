require "../spec_helper"
require "../../src/hotdish/backups/commands/delete"
require "./support/fake_s3"
require "./support/stubs"

private def saved_backup(vm_id : Int64? = nil) : Hotdish::Backups::Backup
  id = Hotdish.db.writer.exec(<<-SQL, vm_id).last_insert_id
    INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status)
    VALUES (1, ?, 'web01', 'manual', 'hotdish/web01/20260101T000000Z-1/', 'succeeded')
    SQL
  Hotdish::Backups::Store.backup(id).should_not be_nil
end

private def delete_count : Int64
  Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup_delete'", as: Int64)
end

private def delete_audit_count : Int64
  Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'backup.delete'", as: Int64)
end

describe Hotdish::Backups::Commands::Delete do
  actor = Hotdish::Audit::Actor.new("josh", "127.0.0.1", "ci")

  it "keeps the job subject and audit details when the VM is gone" do
    fake = FakeS3.new
    begin
      BackupSpecSupport.configure_s3(fake.endpoint)
      backup = saved_backup
      id = Hotdish::Backups::Commands::Delete.new(backup, actor).call
      BackupSpecSupport.wait_idle
      job = Hotdish::Jobs.find(id).should_not be_nil
      job.kind.should eq "backup_delete"
      job.status.should eq "succeeded"
      job.host_id.should eq backup.host_id
      job.vm_id.should be_nil
      job.audit_actor.should eq actor
      job.subject.should eq Hotdish::Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at)
      Hash(String, String).from_json(job.params).should eq({"backup_id" => backup.id.to_s})
      delete_audit_count.should eq 1
      target, details = Hotdish.db.reader.query_one("SELECT target, details FROM audit_log WHERE action = 'backup.delete' AND actor = 'josh'", as: {String, String})
      target.should eq "vm:web01"
      Hash(String, String).from_json(details).should eq({"backup_id" => backup.id.to_s, "prefix" => backup.object_prefix})
    ensure
      fake.close
    end
  end

  it "refuses a running drill before checking S3 or recording a deletion" do
    vm_id = BackupSpecSupport.add_vm
    backup = saved_backup(vm_id)
    Hotdish::Backups::Store.insert_drill(vm_id, backup.id)
    expect_raises(Hotdish::Backups::Error, /is using this backup/) do
      Hotdish::Backups::Commands::Delete.new(backup, actor).call
    end
    delete_count.should eq 0
    delete_audit_count.should eq 0
  end

  it "refuses a second deletion while the first is queued" do
    backup = saved_backup
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, params, actor) VALUES (1, 'backup_delete', 'queued', ?, 'josh')", {"backup_id" => backup.id.to_s}.to_json)
    expect_raises(Hotdish::Backups::Error, /is using this backup/) do
      Hotdish::Backups::Commands::Delete.new(backup, actor).call
    end
    delete_count.should eq 1
    delete_audit_count.should eq 0
  end

  it "checks S3 before recording or enqueueing a deletion" do
    expect_raises(Hotdish::Backups::Unavailable, /S3 isn't set up/) do
      Hotdish::Backups::Commands::Delete.new(saved_backup, actor).call
    end
    delete_count.should eq 0
    delete_audit_count.should eq 0
  end
end
