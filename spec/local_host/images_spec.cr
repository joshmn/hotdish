require "../spec_helper"
require "./support/harness"
require "http/server"
require "digest/sha256"

private def custom_spec(path : String, url : String, checksum : String) : Hotdish::HostTypes::ImageSpec
  base = SpecSupport::Builders.image("amd64")
  base.copy_with(name: "custom-golden", path: path, source_url: url, checksum_url: "", checksum: checksum)
end

private def with_image_server(body : String, &)
  hits = [] of String
  server = HTTP::Server.new do |context|
    hits << context.request.path
    case context.request.path
    when "/golden.qcow2"
      context.response.headers["Last-Modified"] = "Tue, 02 Dec 2026 10:00:00 GMT"
      context.response.content_length = body.bytesize
      context.response.print(body)
    when "/moved.qcow2"
      context.response.status = HTTP::Status::FOUND
      context.response.headers["Location"] = "/golden.qcow2"
    else
      context.response.status = HTTP::Status::NOT_FOUND
    end
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "http://127.0.0.1:#{address.port}", hits
  ensure
    server.close
  end
end

private def plain_harness : SpecSupport::Harness
  harness = SpecSupport::Harness.new
  harness.host.image_fetcher.require_https = false
  harness.host.image_url_check = false
  Dir.mkdir_p(Hotdish::Paths.images)
  harness
end

describe "Hotdish::LocalHost images" do
  it "lists image files with what it knows about each and skips everything else" do
    harness = plain_harness
    dir = Hotdish::Paths.images
    File.write(File.join(dir, "noble.img"), "x" * 10)
    File.write(File.join(dir, ".noble.img.json"), Hotdish::HostTypes::ImageManifest.new("ab" * 32, nil, "https://cloud-images.ubuntu.com/noble.img", "Tue, 02 Dec 2026 10:00:00 GMT", 99_i64).to_json)
    File.write(File.join(dir, "bookworm.qcow2.partial"), "x")
    File.write(File.join(dir, "plain.img"), "y")
    Dir.mkdir_p(File.join(dir, "folder.img"))
    File.symlink("/etc/passwd", File.join(dir, "passwd.img"))
    files = harness.host.list_images
    files.map(&.file).should eq(["noble.img", "plain.img"])
    noble = files.first
    noble.size_bytes.should eq(10)
    noble.sha256.should eq("ab" * 32)
    noble.published.should eq("Tue, 02 Dec 2026 10:00:00 GMT")
    noble.downloaded_at.should eq(99)
    files.last.sha256.should be_nil
  end

  it "downloads a custom image against its own checksum, follows redirects and only once" do
    harness = plain_harness
    body = "pretend cloud image\n" * 500
    path = File.join(Hotdish::Paths.images, "custom-golden-0123456789ab.img")
    with_image_server(body) do |base, hits|
      spec = custom_spec(path, "#{base}/moved.qcow2", "sha256:#{Digest::SHA256.hexdigest(body)}")
      file = harness.host.fetch_image(spec, harness.reporter)
      file.file.should eq("custom-golden-0123456789ab.img")
      file.sha256.should eq(Digest::SHA256.hexdigest(body))
      file.published.should eq("Tue, 02 Dec 2026 10:00:00 GMT")
      File.read(path).should eq(body)
      hits.count("/golden.qcow2").should eq(1)
      harness.host.fetch_image(spec, harness.reporter)
      hits.count("/golden.qcow2").should eq(1)
      harness.reporter.lines.any?(&.includes?("nothing to download")).should be_true
    end
  end

  it "checks sha512 checksums too" do
    harness = plain_harness
    body = "another image"
    path = File.join(Hotdish::Paths.images, "custom-golden-aaaaaaaaaaaa.img")
    with_image_server(body) do |base, _hits|
      spec = custom_spec(path, "#{base}/golden.qcow2", "sha512:#{Digest::SHA512.hexdigest(body)}")
      harness.host.fetch_image(spec, harness.reporter).sha512.should eq(Digest::SHA512.hexdigest(body))
    end
  end

  it "throws away a download whose checksum doesn't match" do
    harness = plain_harness
    path = File.join(Hotdish::Paths.images, "custom-golden-bbbbbbbbbbbb.img")
    with_image_server("real bytes") do |base, _hits|
      spec = custom_spec(path, "#{base}/golden.qcow2", "sha256:#{"0" * 64}")
      expect_raises(Hotdish::Host::Error, /checksum mismatch/) { harness.host.fetch_image(spec, harness.reporter) }
    end
    File.exists?(path).should be_false
    File.exists?("#{path}.partial").should be_false
  end

  it "refuses custom image links that point at the server itself or aren't https" do
    harness = SpecSupport::Harness.new
    path = File.join(Hotdish::Paths.images, "custom-golden-cccccccccccc.img")
    ["https://127.0.0.1/a.img", "https://169.254.169.254/latest/a.img", "http://example.com/a.img"].each do |url|
      expect_raises(Hotdish::Host::Error) { harness.host.fetch_image(custom_spec(path, url, "sha256:#{"0" * 64}"), harness.reporter) }
    end
    File.exists?(path).should be_false
  end

  it "only downloads into the image folder" do
    harness = plain_harness
    expect_raises(Hotdish::Host::Error, /isn't in/) do
      harness.host.fetch_image(custom_spec("/etc/evil.img", "https://example.com/a.img", "sha256:#{"0" * 64}"), harness.reporter)
    end
  end

  it "deletes an image and its notes, but not one a disk is built on" do
    harness = plain_harness
    dir = Hotdish::Paths.images
    busy = File.join(dir, "busy.img")
    File.write(busy, "x")
    File.write(File.join(dir, "free.img"), "x")
    File.write(File.join(dir, ".free.img.json"), "{}")
    harness.runner.on("virsh", "-c", "qemu:///system", "list", "--all", "--name", stdout: "web01\n")
    harness.runner.handle do |command, args, _|
      next unless command == "virsh" && args[2]? == "domblklist"
      SpecSupport::ScriptedRunner.result("Type   Device   Target   Source\n------------------------------------\nfile   disk     vda      /d/web01.qcow2\n")
    end
    harness.runner.handle do |command, args, _|
      next unless command == "qemu-img" && args.includes?("--backing-chain")
      SpecSupport::ScriptedRunner.result(%([{"filename": "/d/web01.qcow2", "backing-filename": "#{busy}", "full-backing-filename": "#{busy}"}, {"filename": "#{busy}"}]))
    end
    expect_raises(Hotdish::Host::Error, /web01 still uses busy.img as a backing file/) { harness.host.delete_image("busy.img") }
    File.exists?(busy).should be_true
    harness.host.delete_image("free.img")
    File.exists?(File.join(dir, "free.img")).should be_false
    File.exists?(File.join(dir, ".free.img.json")).should be_false
    expect_raises(Hotdish::Host::Error) { harness.host.delete_image("../etc/passwd") }
    expect_raises(Hotdish::Host::NotFound) { harness.host.delete_image("gone.img") }
    File.write(File.join(dir, "fetching.img"), "x")
    harness.host.image_store.with_image_lock(File.join(dir, "fetching.img")) do
      expect_raises(Hotdish::Host::Error, /fetching.img is downloading/) { harness.host.delete_image("fetching.img") }
    end
    harness.host.delete_image("fetching.img")
    File.exists?(File.join(dir, "fetching.img")).should be_false
  end

  it "waits for another download of the same image before refreshing it" do
    harness = plain_harness
    path = File.join(Hotdish::Paths.images, "noble.img")
    with_image_server("golden") do |base, hits|
      done = Channel(Nil).new
      harness.host.image_store.with_image_lock(path) do
        spawn do
          begin
            harness.host.refresh_image(custom_spec(path, "#{base}/golden.qcow2", ""), "#{base}/golden.qcow2", "#{base}/SHA256SUMS", harness.reporter)
          rescue Hotdish::Host::Error
          end
          done.send(nil)
        end
        sleep 50.milliseconds
        hits.should be_empty
      end
      done.receive
      hits.should_not be_empty
    end
  end

  it "only refreshes and ensures images inside the image folder" do
    harness = plain_harness
    outside = custom_spec("/etc/evil.img", "https://example.com/a.img", "sha256:#{"0" * 64}")
    expect_raises(Hotdish::Host::Error, /isn't in/) do
      harness.host.refresh_image(outside, "https://example.com/a.img", "https://example.com/SHA256SUMS", harness.reporter)
    end
    expect_raises(Hotdish::Host::Error, /isn't in/) { harness.host.ensure_image(outside, harness.reporter) }
  end
end
