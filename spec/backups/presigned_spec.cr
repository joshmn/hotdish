require "../spec_helper"
require "../../src/hotdish/s3/s3"
require "./support/fake_s3"

module PresignSupport
  PREFIX = "hotdish/web01/20261201T030405Z-7/"

  def self.verify(url : String, keys : Hash(String, String) = {"AKIATEST" => "secret"}, now : Time = Time.utc) : {String, String}?
    uri = URI.parse(url)
    host = uri.port ? "#{uri.host}:#{uri.port}" : uri.host.not_nil!
    FakeS3.presign_problem("GET", host, uri.path, uri.query.not_nil!, keys, now)
  end

  def self.urls(fake : FakeS3, ttl : Time::Span = 6.hours) : Hotdish::HostTypes::RestoreUrls
    Hotdish::S3::Presign.restore_urls(fake.target, PREFIX, Hotdish::Backups::Naming::RESTORE_OBJECTS, ttl)
  end

  def self.seed(fake : FakeS3, disk : Bytes = Random.new(7).random_bytes(300_000)) : Bytes
    fake.objects["#{PREFIX}manifest.json"] = %({"vm_name":"web01"}).to_slice
    fake.objects["#{PREFIX}domain.xml"] = "<domain/>".to_slice
    fake.objects["#{PREFIX}disk.qcow2.zst.age"] = disk
    disk
  end
end

require "../../src/hotdish/backups/naming"

describe Hotdish::S3::Presign do
  it "signs path style urls for a custom endpoint with a port, like minio" do
    target = Hotdish::HostTypes::S3Target.new("https://minio.example.com:9000", "us-east-1", "bkt", "p", "AKIATEST", "secret", true)
    url = Hotdish::S3::Presign.url(target, "p/web01/x/disk.qcow2.zst.age", 6.hours)
    uri = URI.parse(url)
    uri.scheme.should eq("https")
    uri.host.should eq("minio.example.com")
    uri.port.should eq(9000)
    uri.path.should eq("/bkt/p/web01/x/disk.qcow2.zst.age")
    uri.query_params["X-Amz-Expires"].should eq("21600")
    uri.query_params["X-Amz-SignedHeaders"].should eq("host")
    PresignSupport.verify(url).should be_nil
  end

  it "signs virtual host urls for r2 and b2 style endpoints" do
    {"https://abc123.r2.cloudflarestorage.com" => "auto", "https://s3.us-west-004.backblazeb2.com" => "us-west-004"}.each do |endpoint, region|
      target = Hotdish::HostTypes::S3Target.new(endpoint, region, "bkt", "p", "AKIATEST", "secret", false)
      url = Hotdish::S3::Presign.url(target, "p/web01/x/manifest.json", 6.hours)
      uri = URI.parse(url)
      uri.host.should eq("bkt.#{URI.parse(endpoint).host}")
      uri.port.should be_nil
      uri.path.should eq("/p/web01/x/manifest.json")
      uri.query_params["X-Amz-Credential"].should contain("/#{region}/s3/aws4_request")
      PresignSupport.verify(url).should be_nil
    end
  end

  it "signs the default aws endpoint, and falls back to path style for a dotted bucket" do
    aws = Hotdish::HostTypes::S3Target.new("", "eu-west-1", "bkt", "p", "AKIATEST", "secret", false)
    url = Hotdish::S3::Presign.url(aws, "p/k", 6.hours)
    URI.parse(url).host.should eq("bkt.s3.eu-west-1.amazonaws.com")
    PresignSupport.verify(url).should be_nil
    dotted = Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "my.bucket", "p", "AKIATEST", "secret", false)
    url = Hotdish::S3::Presign.url(dotted, "p/k", 6.hours)
    URI.parse(url).host.should eq("s3.example.com")
    URI.parse(url).path.should eq("/my.bucket/p/k")
    PresignSupport.verify(url).should be_nil
  end

  it "produces signatures the fake actually checks" do
    target = Hotdish::HostTypes::S3Target.new("https://minio.example.com:9000", "us-east-1", "bkt", "p", "AKIATEST", "secret", true)
    url = Hotdish::S3::Presign.url(target, "p/k", 6.hours)
    PresignSupport.verify(url.sub("/bkt/p/k", "/bkt/p/other")).not_nil![0].should eq("SignatureDoesNotMatch")
    PresignSupport.verify(url, {"AKIATEST" => "wrong"}).not_nil![0].should eq("SignatureDoesNotMatch")
    PresignSupport.verify(url, now: Time.utc + 7.hours).not_nil![1].should eq("Request has expired")
  end

  it "sizes the window to the backup, at least six hours and at most seven days" do
    Hotdish::S3::Presign.ttl_for(0_i64).should eq(6.hours)
    Hotdish::S3::Presign.ttl_for(10_i64 * 1024 * 1024).should eq(6.hours + 5.seconds)
    hundred_gib = 100_i64 * 1024 * 1024 * 1024
    Hotdish::S3::Presign.ttl_for(hundred_gib).should eq(6.hours + (hundred_gib // (2 * 1024 * 1024)).seconds)
    Hotdish::S3::Presign.ttl_for(50_i64 * 1024 * 1024 * 1024 * 1024).should eq(7.days)
  end

  it "links every object a restore reads and records when they run out" do
    fake = FakeS3.new
    now = Time.utc
    urls = Hotdish::S3::Presign.restore_urls(fake.target, PresignSupport::PREFIX, Hotdish::Backups::Naming::RESTORE_OBJECTS, 8.hours, now)
    urls.objects.keys.sort.should eq(["disk.qcow2.zst.age", "domain.xml", "manifest.json"])
    urls.expires_at.should eq((now + 8.hours).to_unix)
    urls.secrets.should contain(urls.objects["domain.xml"])
    urls.secrets.should contain(URI.parse(urls.objects["domain.xml"]).query_params["X-Amz-Signature"])
  ensure
    fake.try &.close
  end
end

describe Hotdish::S3::UrlReader do
  it "reads and streams objects through the links without ever sending the keys" do
    fake = FakeS3.new
    disk = PresignSupport.seed(fake)
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    reader.head("#{PresignSupport::PREFIX}manifest.json").should eq(19)
    reader.get("#{PresignSupport::PREFIX}domain.xml").should eq("<domain/>")
    io = IO::Memory.new
    seen = [] of Int64?
    reader.download_stream("#{PresignSupport::PREFIX}disk.qcow2.zst.age", io) { |_done, total| seen << total }
    io.to_slice.should eq(disk)
    seen.uniq.should eq([disk.size.to_i64])
    fake.presigned.size.should eq(3)
    fake.requests.size.should eq(3)
    fake.credentials.uniq.should eq(["AKIATEST"])
  ensure
    fake.try &.close
  end

  it "lets a cancel through untouched, from the cancel check or from the progress block" do
    fake = FakeS3.new
    PresignSupport.seed(fake)
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    key = "#{PresignSupport::PREFIX}disk.qcow2.zst.age"
    expect_raises(Hotdish::Jobs::Cancelled) do
      reader.download_stream(key, IO::Memory.new, -> { raise Hotdish::Jobs::Cancelled.new }) { }
    end
    expect_raises(Hotdish::Jobs::Cancelled) do
      reader.download_stream(key, IO::Memory.new) { |_done, _total| raise Hotdish::Jobs::Cancelled.new }
    end
  ensure
    fake.try &.close
  end

  it "picks up where it left off when the connection drops" do
    fake = FakeS3.new
    disk = PresignSupport.seed(fake)
    fake.reset_get_after = 100_000_i64
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    io = IO::Memory.new
    reader.download_stream("#{PresignSupport::PREFIX}disk.qcow2.zst.age", io) { }
    io.to_slice.should eq(disk)
    fake.presigned.size.should eq(2)
  ensure
    fake.try &.close
  end

  it "says plainly that the links ran out when the bucket calls them expired" do
    fake = FakeS3.new
    PresignSupport.seed(fake)
    fake.clock_offset = 7.hours
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    expect_raises(Hotdish::S3::Expired, /download links for this backup expired before the restore finished/) do
      reader.get("#{PresignSupport::PREFIX}domain.xml")
    end
  ensure
    fake.try &.close
  end

  it "fails with the expiry message when the links run out partway through the disk" do
    fake = FakeS3.new
    PresignSupport.seed(fake)
    fake.reset_get_after = 100_000_i64
    fake.expire_after = 1
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    io = IO::Memory.new
    error = expect_raises(Hotdish::S3::Expired) do
      reader.download_stream("#{PresignSupport::PREFIX}disk.qcow2.zst.age", io) { }
    end
    error.message.to_s.should contain("Start the restore again")
    io.size.should eq(100_000)
  ensure
    fake.try &.close
  end

  it "treats a 403 after the recorded expiry as expired even without the word" do
    fake = FakeS3.new
    PresignSupport.seed(fake)
    fake.keys["AKIATEST"] = "rotated"
    clock = -> { Time.utc.to_unix + 9 * 3600 }
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX, clock: clock)
    expect_raises(Hotdish::S3::Expired) { reader.get("#{PresignSupport::PREFIX}domain.xml") }
    fresh = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    expect_raises(Hotdish::S3::Error, "the bucket rejected the download link for domain.xml (403)") { fresh.get("#{PresignSupport::PREFIX}domain.xml") }
  ensure
    fake.try &.close
  end

  it "never puts a link or its signature in an error message" do
    fake = FakeS3.new
    urls = PresignSupport.urls(fake)
    fake.close
    reader = Hotdish::S3::UrlReader.new(urls, PresignSupport::PREFIX)
    error = expect_raises(Hotdish::S3::Error) { reader.get("#{PresignSupport::PREFIX}domain.xml") }
    message = error.message.to_s
    message.should start_with("couldn't download domain.xml")
    urls.secrets.each { |secret| message.should_not contain(secret) }
    message.should_not contain("X-Amz-")
    reader.redact("got #{urls.objects["disk.qcow2.zst.age"]}").should eq("got [redacted]")
  end

  it "refuses keys it has no link for" do
    fake = FakeS3.new
    reader = Hotdish::S3::UrlReader.new(PresignSupport.urls(fake), PresignSupport::PREFIX)
    expect_raises(Hotdish::S3::Error, /isn't part of this backup/) { reader.get("hotdish/other/x") }
    only = Hotdish::HostTypes::RestoreUrls.new({"manifest.json" => PresignSupport.urls(fake).objects["manifest.json"]}, Time.utc.to_unix + 60)
    expect_raises(Hotdish::S3::Error, /didn't send a download link for domain.xml/) do
      Hotdish::S3::UrlReader.new(only, PresignSupport::PREFIX).get("#{PresignSupport::PREFIX}domain.xml")
    end
  ensure
    fake.try &.close
  end
end
