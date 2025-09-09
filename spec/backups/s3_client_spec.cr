require "../spec_helper"
require "../../src/hotdish/s3/s3"
require "./support/fake_s3"

describe Hotdish::S3::Endpoint do
  it "uses path style for a custom endpoint when asked" do
    target = Hotdish::HostTypes::S3Target.new("https://minio.example.com:9000", "us-east-1", "bkt", "p", "a", "s", true)
    resolved = Hotdish::S3::Endpoint.resolve(target)
    resolved.virtual_host.should be_false
    resolved.uri.to_s.should eq("https://minio.example.com:9000")
  end

  it "uses virtual host style when path style is off" do
    target = Hotdish::HostTypes::S3Target.new("https://abc.r2.cloudflarestorage.com", "auto", "bkt", "p", "a", "s", false)
    resolved = Hotdish::S3::Endpoint.resolve(target)
    resolved.virtual_host.should be_true
    resolved.uri.host.should eq("bkt.abc.r2.cloudflarestorage.com")
  end

  it "forces path style for ip addresses and localhost" do
    ["http://127.0.0.1:9000", "http://localhost:9000", "http://[::1]:9000"].each do |endpoint|
      target = Hotdish::HostTypes::S3Target.new(endpoint, "us-east-1", "bkt", "p", "a", "s", false)
      Hotdish::S3::Endpoint.resolve(target).virtual_host.should be_false
    end
  end

  it "uses path style when the bucket name has a dot, whatever was asked" do
    target = Hotdish::HostTypes::S3Target.new("https://s3.example.com", "us-east-1", "my.backups.bucket", "p", "a", "s", false)
    resolved = Hotdish::S3::Endpoint.resolve(target)
    resolved.virtual_host.should be_false
    resolved.uri.host.should eq("s3.example.com")
    aws = Hotdish::HostTypes::S3Target.new("", "eu-west-1", "a.b", "p", "a", "s", false)
    Hotdish::S3::Endpoint.resolve(aws).virtual_host.should be_false
  end

  it "defaults to the regional aws endpoint" do
    target = Hotdish::HostTypes::S3Target.new("", "eu-west-1", "bkt", "p", "a", "s", true)
    Hotdish::S3::Endpoint.resolve(target).uri.to_s.should eq("https://s3.eu-west-1.amazonaws.com")
    virtual = Hotdish::HostTypes::S3Target.new("", "eu-west-1", "bkt", "p", "a", "s", false)
    Hotdish::S3::Endpoint.resolve(virtual).uri.host.should eq("bkt.s3.eu-west-1.amazonaws.com")
  end

  it "adds a scheme when the endpoint has none" do
    target = Hotdish::HostTypes::S3Target.new("s3.example.com", "us-east-1", "bkt", "p", "a", "s", true)
    Hotdish::S3::Endpoint.resolve(target).uri.to_s.should eq("https://s3.example.com")
  end

  it "strips only the leading bucket segment" do
    Hotdish::S3::Endpoint.strip_bucket("/bkt/a/b", "bkt").should eq("/a/b")
    Hotdish::S3::Endpoint.strip_bucket("/bkt", "bkt").should eq("/")
    Hotdish::S3::Endpoint.strip_bucket("/bkt/bkt/x", "bkt").should eq("/bkt/x")
    Hotdish::S3::Endpoint.strip_bucket("/bktx/a", "bkt").should eq("/bktx/a")
  end
end

describe Hotdish::S3 do
  it "builds a target from settings" do
    Hotdish::S3.target?.should be_nil
    Hotdish::Settings.set("s3.bucket", "mybucket")
    Hotdish::Settings.set("s3.prefix", "/hotdish/")
    Hotdish::Settings.set("s3.endpoint", "http://127.0.0.1:9000")
    Hotdish::Settings.set("s3.path_style", "true")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    target = Hotdish::S3.target?.not_nil!
    target.bucket.should eq("mybucket")
    target.prefix.should eq("hotdish")
    target.access_key.should eq("AK")
    target.path_style.should be_true
    target.region.should eq("us-east-1")
  end

  it "joins key parts without doubled slashes" do
    Hotdish::S3.join("a/", "/b", "", "c").should eq("a/b/c")
  end
end

describe Hotdish::S3::Client do
  it "puts, gets, heads, lists and deletes" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    client.put("hotdish/a/one.txt", "hello")
    client.put("hotdish/a/two.txt", "world!")
    client.put("hotdish/b/three.txt", "x")
    client.get("hotdish/a/one.txt").should eq("hello")
    client.head("hotdish/a/two.txt").should eq(6)
    client.head("hotdish/missing").should be_nil
    client.list("hotdish/a/").should eq(["hotdish/a/one.txt", "hotdish/a/two.txt"])
    client.delete("hotdish/a/one.txt")
    client.head("hotdish/a/one.txt").should be_nil
    client.delete_prefix("hotdish/a/").should eq(1)
    client.list("hotdish/").should eq(["hotdish/b/three.txt"])
    fake.close
  end

  it "rewrites paths for virtual host addressing and still signs correctly" do
    fake = FakeS3.new
    fake.virtual_host = true
    target = fake.target(path_style: false)
    resolved = Hotdish::S3::Resolved.new(URI.parse(fake.endpoint), true)
    client = Hotdish::S3::Client.new(target, resolved: resolved)
    client.put("hotdish/vm/disk", "abc")
    fake.objects.keys.should eq(["hotdish/vm/disk"])
    client.get("hotdish/vm/disk").should eq("abc")
    client.list("hotdish/").should eq(["hotdish/vm/disk"])
    fake.requests.none?(&.includes?("/bkt/")).should be_true
    fake.close
  end

  it "raises a readable error for a missing key" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error, /no object nope in the bucket/) { client.get("nope") }
    fake.close
  end

  it "uploads a small stream as a single put and reports the sha" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    data = Random::Secure.random_bytes(1000)
    seen = [] of Int64
    upload = client.upload_stream("k/small", IO::Memory.new(data)) { |bytes| seen << bytes }
    upload.bytes.should eq(1000)
    upload.sha256.should eq(Digest::SHA256.hexdigest(data))
    fake.objects["k/small"].should eq(data)
    seen.last.should eq(1000)
    fake.uploads.should be_empty
    fake.close
  end

  it "uploads an empty stream" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    upload = client.upload_stream("k/empty", IO::Memory.new) { |_| }
    upload.bytes.should eq(0)
    fake.objects["k/empty"].size.should eq(0)
    fake.close
  end

  it "streams a large input as multipart parts without needing the whole thing in memory" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 256_i64 * 1024)
    data = Random::Secure.random_bytes(256 * 1024 * 5 + 1234)
    reader, writer = IO.pipe
    spawn do
      offset = 0
      while offset < data.size
        chunk = {7919, data.size - offset}.min
        writer.write(data[offset, chunk])
        offset += chunk
      end
      writer.close
    end
    progress = [] of Int64
    upload = client.upload_stream("k/big", reader) { |bytes| progress << bytes }
    upload.parts.should eq(6)
    upload.bytes.should eq(data.size)
    upload.sha256.should eq(Digest::SHA256.hexdigest(data))
    fake.objects["k/big"].should eq(data)
    fake.completed.size.should eq(1)
    fake.aborted.should be_empty
    progress.last.should eq(data.size)
    progress.should eq(progress.sort)
    fake.close
  end

  it "handles an input that is an exact multiple of the part size" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 64_i64 * 1024)
    data = Random::Secure.random_bytes(64 * 1024 * 3)
    upload = client.upload_stream("k/exact", IO::Memory.new(data)) { |_| }
    upload.parts.should eq(3)
    fake.objects["k/exact"].should eq(data)
    fake.close
  end

  it "aborts the multipart upload when a part fails" do
    fake = FakeS3.new
    fake.fail_part = 3
    client = Hotdish::S3::Client.new(fake.target, 64_i64 * 1024)
    data = Random::Secure.random_bytes(64 * 1024 * 6)
    expect_raises(Hotdish::S3::Error) { client.upload_stream("k/fail", IO::Memory.new(data)) { |_| } }
    fake.aborted.size.should eq(1)
    fake.completed.should be_empty
    fake.uploads.should be_empty
    fake.objects.has_key?("k/fail").should be_false
    fake.close
  end

  it "aborts when the source stream raises" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 64_i64 * 1024)
    source = FlakyIO.new(64 * 1024 * 3)
    expect_raises(IO::Error, /boom/) { client.upload_stream("k/flaky", source) { |_| } }
    fake.aborted.size.should eq(1)
    fake.objects.has_key?("k/flaky").should be_false
    fake.close
  end

  it "aborts when cancelled" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 64_i64 * 1024)
    data = Random::Secure.random_bytes(64 * 1024 * 5)
    calls = 0
    cancel = -> { calls += 1; raise Hotdish::S3::Cancelled.new if calls > 3 }
    expect_raises(Hotdish::S3::Cancelled) { client.upload_stream("k/cancel", IO::Memory.new(data), cancel: cancel) { |_| } }
    fake.aborted.size.should eq(1)
    fake.objects.has_key?("k/cancel").should be_false
    fake.close
  end

  it "aborts when the before_complete check raises" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 64_i64 * 1024)
    data = Random::Secure.random_bytes(64 * 1024 * 3)
    check = -> { raise Hotdish::S3::Error.new("encryption process failed") }
    expect_raises(Hotdish::S3::Error, /encryption process failed/) { client.upload_stream("k/check", IO::Memory.new(data), before_complete: check) { |_| } }
    fake.aborted.size.should eq(1)
    fake.objects.has_key?("k/check").should be_false
    fake.close
  end

  it "downloads to an io with progress" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    data = Random::Secure.random_bytes(3_000_000)
    client.put("k/dl", data)
    sink = IO::Memory.new
    done = [] of {Int64, Int64?}
    bytes = client.download_stream("k/dl", sink) { |read, total| done << {read, total} }
    bytes.should eq(data.size)
    sink.to_slice.should eq(data)
    done.last.should eq({data.size.to_i64, data.size.to_i64})
    fake.close
  end

  it "raises on download of a missing key" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error) { client.download_stream("missing", IO::Memory.new) { |_, _| } }
    fake.close
  end

  it "reports a connection failure as an s3 error" do
    target = Hotdish::HostTypes::S3Target.new("http://127.0.0.1:1", "us-east-1", "bkt", "p", "a", "s", true)
    client = Hotdish::S3::Client.new(target)
    expect_raises(Hotdish::S3::Error) { client.get("x") }
  end

  it "runs the settings test against the fake" do
    fake = FakeS3.new
    Hotdish::Settings.set("s3.bucket", "bkt")
    Hotdish::Settings.set("s3.endpoint", fake.endpoint)
    Hotdish::Settings.set("s3.path_style", "true")
    Hotdish::Settings.set_secret("s3.access_key", "AK")
    Hotdish::Settings.set_secret("s3.secret_key", "SK")
    message = Hotdish::S3.test
    message.should contain("wrote, read back and deleted")
    fake.objects.should be_empty
    fake.close
  end

  it "fails the settings test when not configured" do
    expect_raises(Hotdish::S3::Error, /isn't configured/) { Hotdish::S3.test }
  end
end

describe "Hotdish::S3::Client resilience" do
  it "retries 503s on a small put with backoff and then succeeds" do
    fake = FakeS3.new
    fake.fail_next = 2
    client = Hotdish::S3::Client.new(fake.target)
    client.put("k/retry", "hello")
    fake.objects["k/retry"].should eq("hello".to_slice)
    fake.requests.count(&.starts_with?("PUT")).should eq(3)
    fake.close
  end

  it "retries 429s too" do
    fake = FakeS3.new
    fake.fail_next = 1
    fake.fail_status = 429
    client = Hotdish::S3::Client.new(fake.target)
    client.put("k/slow", "x")
    fake.objects.has_key?("k/slow").should be_true
    fake.close
  end

  it "gives up after five attempts" do
    fake = FakeS3.new
    fake.fail_next = 50
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error, /the s3 request failed/) { client.put("k/never", "x") }
    fake.requests.size.should eq(5)
    fake.close
  end

  it "does not retry a 403" do
    fake = FakeS3.new
    fake.fail_next = 5
    fake.fail_status = 403
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error) { client.put("k/denied", "x") }
    fake.requests.size.should eq(1)
    fake.close
  end

  it "retries the multipart start, a part and the completion" do
    fake = FakeS3.new
    client = Hotdish::S3::Client.new(fake.target, 5000_i64)
    data = Random::Secure.random_bytes(12_000)
    fake.fail_next = 1
    upload = client.upload_stream("k/multi", IO::Memory.new(data)) { |_| }
    upload.parts.should eq(3)
    fake.objects["k/multi"].should eq(data)
    fake.aborted.should be_empty
    fake.close
  end

  it "retries a part that failed once and still completes" do
    fake = FakeS3.new
    fake.flaky_part = 2
    fake.flaky_times = 2
    client = Hotdish::S3::Client.new(fake.target, 5000_i64)
    data = Random::Secure.random_bytes(12_000)
    client.upload_stream("k/parts", IO::Memory.new(data)) { |_| }
    fake.objects["k/parts"].should eq(data)
    fake.requests.count(&.includes?("partNumber=2")).should eq(3)
    fake.aborted.should be_empty
    fake.close
  end

  it "sends Content-MD5 and fails on a bad checksum from the server" do
    fake = FakeS3.new
    fake.corrupt_etag = true
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error, /checksum/) { client.put("k/etag", "payload") }
    fake.close
  end

  it "fails a multipart upload whose part etag does not match and aborts it" do
    fake = FakeS3.new
    fake.corrupt_etag = true
    client = Hotdish::S3::Client.new(fake.target, 5000_i64)
    expect_raises(Hotdish::S3::Error, /checksum/) { client.upload_stream("k/bad", IO::Memory.new(Random::Secure.random_bytes(12_000))) { |_| } }
    fake.aborted.size.should eq(1)
    fake.objects.should be_empty
    fake.close
  end

  it "resumes a download with a range request after the connection is reset mid stream" do
    fake = FakeS3.new
    data = Random::Secure.random_bytes(3_000_000)
    fake.objects["k/big"] = data
    fake.reset_get_after = 1_000_000_i64
    client = Hotdish::S3::Client.new(fake.target)
    sink = IO::Memory.new
    total = client.download_stream("k/big", sink) { |_, _| }
    total.should eq(3_000_000)
    sink.to_slice.should eq(data)
    fake.requests.count(&.starts_with?("GET")).should eq(2)
    fake.close
  end

  it "fails the download when the server ignores the range request" do
    fake = FakeS3.new
    fake.objects["k/big"] = Random::Secure.random_bytes(2_000_000)
    fake.reset_get_after = 500_000_i64
    fake.ignore_range = true
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error, /ignored the range/) { client.download_stream("k/big", IO::Memory.new) { |_, _| } }
    fake.close
  end

  it "retries 503s on a download before any bytes arrive" do
    fake = FakeS3.new
    data = Random::Secure.random_bytes(1000)
    fake.objects["k/x"] = data
    fake.fail_get_times = 2
    client = Hotdish::S3::Client.new(fake.target)
    sink = IO::Memory.new
    client.download_stream("k/x", sink) { |_, _| }
    sink.to_slice.should eq(data)
    fake.requests.count(&.starts_with?("GET")).should eq(3)
    fake.close
  end

  it "finds and aborts incomplete multipart uploads under a prefix" do
    fake = FakeS3.new
    fake.uploads["orphan1"] = {} of Int32 => Bytes
    fake.upload_keys["orphan1"] = "hotdish/web01/20260101T000000Z-1/disk.qcow2.zst.age"
    fake.uploads["other"] = {} of Int32 => Bytes
    fake.upload_keys["other"] = "elsewhere/x"
    client = Hotdish::S3::Client.new(fake.target)
    client.incomplete_uploads("hotdish/").should eq([{"hotdish/web01/20260101T000000Z-1/disk.qcow2.zst.age", "orphan1"}])
    client.abort_incomplete("hotdish/").should eq(1)
    fake.aborted.should eq(["orphan1"])
    fake.uploads.has_key?("other").should be_true
    fake.close
  end

  it "refuses to read a huge object into memory" do
    fake = FakeS3.new
    fake.objects["k/huge"] = Bytes.new(2000)
    client = Hotdish::S3::Client.new(fake.target)
    expect_raises(Hotdish::S3::Error, /over the 1000 byte limit for reading it/) { client.get("k/huge", 1000_i64) }
    fake.close
  end
end

class FlakyIO < IO
  def initialize(@good : Int32)
  end

  def read(slice : Bytes) : Int32
    if @good <= 0
      raise IO::Error.new("boom")
    end
    count = {slice.size, @good, 4096}.min
    slice[0, count].fill(65_u8)
    @good -= count
    count
  end

  def write(slice : Bytes) : Nil
  end
end
