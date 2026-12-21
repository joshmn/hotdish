require "../spec_helper"
require "../../src/hotdish/backups/**"
require "../auth/route_support"
require "./support/fake_s3"
require "./support/stubs"

private def finished_speed_test(tests : Hotdish::Backups::SpeedTests, id : Int64) : Hotdish::Backups::SpeedTests::Result
  deadline = Time.instant + 5.seconds
  loop do
    result = tests.result(id) || raise "no speed test"
    return result unless result.running
    raise "speed test did not finish" if Time.instant >= deadline
    sleep 10.milliseconds
  end
end

describe Hotdish::Backups::SpeedTests do
  it "shows both rates, verifies the object and removes only its own temporary data" do
    fake = FakeS3.new
    fake.objects["first/keep"] = "existing".to_slice
    actor = Hotdish::Audit::Actor.system
    id = Hotdish::Backups::Destinations.add("Primary", "s3", fake.target("first"), actor)
    browser = signed_in_browser
    path = "/system/integrations/destinations"
    browser.get(path).body.should contain("Run speed test")
    reply = browser.post(path, {"_csrf" => browser.csrf, "operation" => "speed_test", "size_mib" => "1", "id" => id.to_s})
    reply.location.should eq("#{path}#speed-#{id}")
    result = finished_speed_test(Hotdish.application.speed_tests, id)
    result.error.should be_nil
    (result.upload || 0_i64).should be > 0
    (result.download || 0_i64).should be > 0
    fragment = browser.get("#{path}?speed_status=#{id}").body
    fragment.should contain("Verified and deleted")
    fragment.should contain("Mbps")
    fragment.should_not contain("AKIATEST")
    fake.requests.any?(&.starts_with?("PUT /bkt/first/_hotdish/speed-test-")).should be_true
    fake.objects.keys.should eq(["first/keep"])
    Hotdish.db.reader.query_one("SELECT count(*) FROM backups", as: Int64).should eq(0)
  ensure
    fake.try(&.close)
  end

  it "keeps the original S3 prefix and cleans up after a failed download" do
    fake = FakeS3.new
    fake.fail_get_times = 5
    previous = Hotdish::S3::Client.backoff
    Hotdish::S3::Client.backoff = 1.millisecond
    BackupSpecSupport.configure_s3(fake.endpoint)
    tests = Hotdish::Backups::SpeedTests.new
    tests.start(0_i64, 1, Hotdish::Audit::Actor.system)
    result = finished_speed_test(tests, 0_i64)
    result.error.should_not be_nil
    fake.requests.any?(&.starts_with?("DELETE /bkt/hotdish/_hotdish/speed-test-")).should be_true
    fake.objects.should be_empty
  ensure
    Hotdish::S3::Client.backoff = previous if previous
    fake.try(&.close)
  end

  it "rejects arbitrary sizes, concurrent runs and stale cancel requests" do
    fake = FakeS3.new
    actor = Hotdish::Audit::Actor.system
    id = Hotdish::Backups::Destinations.add("Primary", "s3", fake.target, actor)
    tests = Hotdish::Backups::SpeedTests.new
    expect_raises(Hotdish::Backups::ValidationError) { tests.start(id, 999, actor) }
    tests.start(id, 1, actor)
    expect_raises(Hotdish::Backups::ValidationError) { tests.start(id, 1, actor) }
    expect_raises(Hotdish::Backups::ValidationError) { tests.cancel(id, "stale") }
    state = tests.result(id) || raise "missing test"
    tests.cancel(id, state.token)
    finished_speed_test(tests, id).phase.should eq("Cancelled")
    fake.objects.should be_empty
  ensure
    fake.try(&.close)
  end
end
