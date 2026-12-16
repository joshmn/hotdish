require "../spec_helper"
require "./support/all"
require "../../src/hotdish/isos"

describe "ISO download recovery" do
  it "rebuilds a waiting download with the original actor and SHA-512 checksum" do
    host = VMSpec.setup
    Hotdish::Isos.install_waiting
    Hotdish::Isos.set_folder(host, "/srv/isos", VMSpec.actor)
    link = "https://example.com/disk.iso"
    iso_id = Hotdish.db.writer.exec(<<-SQL, host.id, link).last_insert_id
      INSERT INTO isos (host_id, name, source, source_url, status, created_by)
      VALUES (?, 'boot.iso', 'url', ?, 'downloading', 'alex')
      SQL
    checksum = "b" * 128
    params = {"iso" => "boot.iso", "url" => link, "sha512" => checksum}.to_json
    job_id = Hotdish.db.writer.exec(<<-SQL, host.id, params, iso_id).last_insert_id
      INSERT INTO jobs (host_id, kind, status, params, actor, subject_type, subject_id, subject_label)
      VALUES (?, 'iso.download', 'waiting', ?, 'alex', 'iso', ?, 'boot.iso')
      SQL
    Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, ?)", job_id, host.id)
    Hotdish.db.writer.exec("UPDATE isos SET job_id = ? WHERE id = ?", job_id, iso_id)
    Hotdish::Jobs::Slots.resume_on_boot.should eq 1
    VMSpec.wait_idle
    host.iso_downloads.should eq [Hotdish::HostTypes::IsoDownload.new("/srv/isos", "boot.iso", link, nil, checksum)]
    Hotdish::Jobs.find(job_id).try(&.status).should eq "succeeded"
    Hotdish::Isos::Repo.find!(iso_id).ready?.should be_true
    actor, details = Hotdish.db.reader.query_one("SELECT actor, details FROM audit_log WHERE action = 'iso.downloaded'", as: {String, String})
    actor.should eq "alex"
    JSON.parse(details)["checksum"].as_s.should eq "sha512"
  ensure
    Hotdish::Jobs::Slots.unregister("iso.download")
  end
end
