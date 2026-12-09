require "../spec_helper"
require "http/server"
require "./support/harness"

describe "Hotdish::LocalHost console" do
  it "returns nothing for a missing log" do
    harness = SpecSupport::Harness.new
    harness.host.console_log("web01").should eq("")
    harness.host.console_read("web01", 0_i64).should eq({"", 0_i64})
  end

  it "returns the tail of the log" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    File.write(Hotdish::Paths.console_log("web01"), "0123456789")
    harness.host.console_log("web01", 4).should eq("6789")
    harness.host.console_log("web01").should eq("0123456789")
  end

  it "reads from an offset and returns the new offset" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    path = Hotdish::Paths.console_log("web01")
    File.write(path, "boot line 1\n")
    text, offset = harness.host.console_read("web01", 0_i64)
    text.should eq("boot line 1\n")
    offset.should eq(12)
    File.open(path, "a") { |file| file << "boot line 2\n" }
    text, offset = harness.host.console_read("web01", offset)
    text.should eq("boot line 2\n")
    offset.should eq(24)
    harness.host.console_read("web01", offset).should eq({"", 24_i64})
  end

  it "starts over when the log was truncated or rotated" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    path = Hotdish::Paths.console_log("web01")
    File.write(path, "fresh\n")
    harness.host.console_read("web01", 5000_i64).should eq({"fresh\n", 6_i64})
    harness.host.console_read("web01", -3_i64).should eq({"sh\n", 6_i64})
  end

  it "does not split a multibyte character across reads" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    path = Hotdish::Paths.console_log("web01")
    bytes = "ok ☃".to_slice
    File.write(path, bytes[0, bytes.size - 1])
    text, offset = harness.host.console_read("web01", 0_i64)
    text.should eq("ok ")
    offset.should eq(3)
    File.write(path, bytes)
    text, offset = harness.host.console_read("web01", offset)
    text.should eq("☃")
    offset.should eq(bytes.size)
  end

  it "goes through the privileged helper with the documented arguments" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    File.write(Hotdish::Paths.console_log("web01"), "hello")
    harness.host.console_read("web01", 2_i64)
    call = harness.runner.calls.find { |entry| entry.args.includes?("console-read") }.not_nil!
    call.command.should eq("sudo")
    call.args.should eq(["-n", Hotdish::Paths.helper, "console-read", "web01", "2", "262144"])
    harness.runner.calls.none? { |entry| entry.command == "cat" || entry.command == "tail" }.should be_true
  end

  it "refuses odd vm names and surfaces helper failures" do
    harness = SpecSupport::Harness.new
    expect_raises(Hotdish::Host::Error, /isn't a valid VM name/) { harness.host.console_read("../etc", 0_i64) }
    harness.runner.on("sudo", ["-n"], stderr: "boom", exit_code: 3)
    expect_raises(Hotdish::Host::Error, /boom/) { harness.host.console_read("web01", 0_i64) }
  end

  it "scrubs invalid bytes" do
    harness = SpecSupport::Harness.new
    Dir.mkdir_p(Hotdish::Paths.console_logs)
    File.write(Hotdish::Paths.console_log("web01"), Bytes[0x61, 0xFF, 0x62])
    harness.host.console_log("web01").should eq("a�b")
  end
end

describe "Hotdish::LocalHost#open_vnc" do
  it "connects to the port derived from vncdisplay" do
    harness = SpecSupport::Harness.new
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    display = port - 5900
    if display < 0
      server.close
      next
    end
    harness.runner.on("virsh", "-c", "qemu:///system", "vncdisplay", stdout: "127.0.0.1:#{display}\n")
    accepted = Channel(Nil).new
    spawn do
      server.accept.close
      accepted.send(nil)
    end
    socket = harness.host.open_vnc("web01")
    socket.should be_a(TCPSocket)
    accepted.receive
    socket.close
    server.close
  end

  it "raises when the domain has no display" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", "-c", "qemu:///system", "vncdisplay", stderr: "error: Requested operation is not valid: domain is not running", exit_code: 1)
    expect_raises(Hotdish::Host::Error, /no VNC display/) { harness.host.open_vnc("web01") }
  end
end

describe Hotdish::LocalHost::SerialSession do
  it "moves bytes both ways through a pty and closes the process" do
    session = Hotdish::LocalHost::SerialSession.open("/bin/cat", [] of String)
    session.write("hello\n".to_slice)
    buffer = Bytes.new(64)
    received = IO::Memory.new
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && !received.to_s.includes?("hello")
      count = session.read(buffer)
      break if count == 0
      received.write(buffer[0, count])
    end
    received.to_s.should contain("hello")
    session.close
    session.closed?.should be_true
    deadline = Time.instant + 5.seconds
    while !session.exited? && Time.instant < deadline
      sleep 20.milliseconds
    end
    session.exited?.should be_true
  end

  it "reports EOF when the process exits" do
    session = Hotdish::LocalHost::SerialSession.open("/bin/echo", ["bye"])
    text = IO::Memory.new
    buffer = Bytes.new(64)
    loop do
      count = session.read(buffer)
      break if count == 0
      text.write(buffer[0, count])
    end
    text.to_s.should contain("bye")
    session.close
  end

  it "raises for a command that cannot start" do
    expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::SerialSession.open("/nonexistent/virsh", [] of String) }
  end
end

describe Hotdish::LocalHost::Streamer do
  it "streams stdout and stderr lines to the reporter and returns the exit code" do
    reporter = Hotdish::Jobs::MemoryReporter.new
    code = Hotdish::LocalHost::Streamer.run("/bin/sh", ["-c", "echo one; echo two >&2; echo three; exit 3"], reporter)
    code.should eq(3)
    reporter.lines.sort.should eq(["one", "three", "two"])
  end

  it "redacts secrets" do
    reporter = Hotdish::Jobs::MemoryReporter.new
    Hotdish::LocalHost::Streamer.run("/bin/sh", ["-c", "echo token abc123"], reporter, redact: ["abc123"])
    reporter.lines.should eq(["token [redacted]"])
  end

  it "raises for a missing command" do
    expect_raises(Hotdish::Host::Error) { Hotdish::LocalHost::Streamer.run("/nonexistent/thing", [] of String, Hotdish::Jobs::MemoryReporter.new) }
  end

  it "stops when the job is cancelled" do
    reporter = Hotdish::Jobs::MemoryReporter.new
    reporter.cancelled = true
    expect_raises(Hotdish::Jobs::Cancelled) { Hotdish::LocalHost::Streamer.run("/bin/sh", ["-c", "echo a; sleep 5; echo b"], reporter) }
  end
end

describe "Hotdish::LocalHost#apt_upgrade" do
  it "streams the helper output and fails on a nonzero exit" do
    harness = SpecSupport::Harness.new
    script = File.join(harness.root, "helper.sh")
    File.write(script, "#!/bin/sh\necho \"running $1\"\nexit 0\n")
    File.chmod(script, 0o755)
    ENV["HOTDISH_HELPER"] = script
    begin
      harness.host.sudo = [] of String
      harness.host.apt_upgrade(harness.reporter)
      harness.reporter.lines.should contain("running apt-upgrade")
      File.write(script, "#!/bin/sh\necho broken\nexit 4\n")
      expect_raises(Hotdish::Host::Error, /exited with code 4/) { harness.host.apt_upgrade(harness.reporter) }
    ensure
      ENV.delete("HOTDISH_HELPER")
    end
  end
end

private def plain_fetcher : Hotdish::LocalHost::ImageFetcher
  fetcher = Hotdish::LocalHost::ImageFetcher.new
  fetcher.require_https = false
  fetcher
end

describe Hotdish::LocalHost::ImageFetcher do
  it "refuses plain http urls by default and leaves the old image alone" do
    path = File.join(SpecSupport.tmpdir, "a.img")
    File.write(path, "old")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    expect_raises(Hotdish::Host::Error, /must be https/) do
      Hotdish::LocalHost::ImageFetcher.new.fetch(image, "http://example.test/a.img", "https://example.test/sums", Hotdish::Jobs::MemoryReporter.new)
    end
    expect_raises(Hotdish::Host::Error, /must be https/) do
      Hotdish::LocalHost::ImageFetcher.new.fetch(image, "https://example.test/a.img", "http://example.test/sums", Hotdish::Jobs::MemoryReporter.new)
    end
    File.read(path).should eq("old")
  end

  it "removes the partial file when the download is cancelled midway" do
    body = "x" * (2 * 1024 * 1024)
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/a.img"
        context.response.content_length = body.bytesize
        context.response.print(body)
      when "/sums" then context.response.print("#{Digest::SHA256.hexdigest(body)} *a.img\n")
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    path = File.join(SpecSupport.tmpdir, "a.img")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    reporter = Hotdish::Jobs::MemoryReporter.new
    reporter.cancelled = true
    base = "http://127.0.0.1:#{address.port}"
    expect_raises(Hotdish::Jobs::Cancelled) { plain_fetcher.fetch(image, "#{base}/a.img", "#{base}/sums", reporter) }
    File.exists?("#{path}.partial").should be_false
    File.exists?(path).should be_false
    server.close
  end

  it "downloads, follows redirects, verifies the checksum and swaps atomically" do
    body = "pretend this is a cloud image\n" * 1000
    digest = Digest::SHA256.hexdigest(body)
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/images/latest.img"
        context.response.status = HTTP::Status::FOUND
        context.response.headers["Location"] = "/files/noble.img"
      when "/files/noble.img"
        context.response.content_length = body.bytesize
        context.response.print(body)
      when "/images/SHA256SUMS"
        context.response.print("deadbeef *other.img\n#{digest} *noble.img\n")
      else
        context.response.status = HTTP::Status::NOT_FOUND
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    path = File.join(Hotdish::Paths.images, "noble.img")
    Dir.mkdir_p(Hotdish::Paths.images)
    File.write(path, "old image")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    reporter = Hotdish::Jobs::MemoryReporter.new
    base = "http://127.0.0.1:#{address.port}"
    result = plain_fetcher.fetch(image, "#{base}/files/noble.img", "#{base}/images/SHA256SUMS", reporter)
    result.should eq(digest)
    File.read(path).should eq(body)
    File.exists?("#{path}.partial").should be_false
    reporter.updates.map(&.phase).should contain("fetching checksums")
    reporter.updates.map(&.phase).should contain("swapping in noble.img")
    server.close
  end

  it "follows a redirect for the download itself" do
    body = "image bytes"
    digest = Digest::SHA256.hexdigest(body)
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/latest.img"
        context.response.status = HTTP::Status::MOVED_PERMANENTLY
        context.response.headers["Location"] = "/real.img"
      when "/real.img"
        context.response.print(body)
      when "/sums"
        context.response.print("#{digest}  latest.img\n")
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    path = File.join(root, "latest.img")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    base = "http://127.0.0.1:#{address.port}"
    plain_fetcher.fetch(image, "#{base}/latest.img", "#{base}/sums", Hotdish::Jobs::MemoryReporter.new).should eq(digest)
    File.read(path).should eq(body)
    server.close
  end

  it "rejects a checksum mismatch and keeps the old image" do
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/a.img" then context.response.print("tampered")
      when "/sums"  then context.response.print("#{"0" * 64} *a.img\n")
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    root = SpecSupport.tmpdir
    path = File.join(root, "a.img")
    File.write(path, "old")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    base = "http://127.0.0.1:#{address.port}"
    expect_raises(Hotdish::Host::Error, /checksum mismatch/) do
      plain_fetcher.fetch(image, "#{base}/a.img", "#{base}/sums", Hotdish::Jobs::MemoryReporter.new)
    end
    File.read(path).should eq("old")
    File.exists?("#{path}.partial").should be_false
    server.close
  end

  it "fails when the checksum file has no entry" do
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/a.img" then context.response.print("x")
      when "/sums"  then context.response.print("#{"0" * 64} *b.img\n")
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    path = File.join(SpecSupport.tmpdir, "a.img")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    base = "http://127.0.0.1:#{address.port}"
    expect_raises(Hotdish::Host::Error, /no checksum for a.img/) do
      plain_fetcher.fetch(image, "#{base}/a.img", "#{base}/sums", Hotdish::Jobs::MemoryReporter.new)
    end
    server.close
  end

  it "fails on a 404 download" do
    server = HTTP::Server.new do |context|
      if context.request.path == "/sums"
        context.response.print("#{"0" * 64} *a.img\n")
      else
        context.response.status = HTTP::Status::NOT_FOUND
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    path = File.join(SpecSupport.tmpdir, "a.img")
    image = SpecSupport::Builders.image
    image = Hotdish::HostTypes::ImageSpec.new(image.name, path, image.osinfo, image.family, image.arch, image.username, image.guest_agent_package)
    base = "http://127.0.0.1:#{address.port}"
    expect_raises(Hotdish::Host::Error, /404/) do
      plain_fetcher.fetch(image, "#{base}/a.img", "#{base}/sums", Hotdish::Jobs::MemoryReporter.new)
    end
    server.close
  end
end

private def fake_proc(root : String) : String
  proc = File.join(root, "fakeproc")
  Dir.mkdir_p(proc)
  File.write(File.join(proc, "meminfo"), SpecSupport.fixture("local_host/proc_meminfo.txt"))
  proc
end

describe "Hotdish::LocalHost#capacity" do
  it "adds up storage, memory and allocations" do
    harness = SpecSupport::Harness.new
    harness.host.proc_root = fake_proc(harness.root)
    Dir.mkdir_p(Hotdish::Paths.disks)
    Dir.mkdir_p(Hotdish::Paths.scratch)
    File.write(Hotdish::Paths.disk("hdl-t3"), "x")
    File.write(Hotdish::Paths.disk("hdl-t4"), "x")
    harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: SpecSupport.fixture("local_host/list_all_name.txt"))
    harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "hdl-t3", stdout: SpecSupport.fixture("local_host/dominfo_running.txt"))
    harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", "hdl-t4", stdout: SpecSupport.fixture("local_host/dominfo_shutoff.txt"))
    harness.runner.on("qemu-img", "info", stdout: SpecSupport.fixture("local_host/qemu_img_info.json"))
    harness.runner.on("df", ["-B1", "--output=size,avail", Hotdish::Paths.host], stdout: "1B-blocks Avail\n1000000000000 400000000000\n")
    harness.runner.on("df", ["-B1", "--output=size,avail", Hotdish::Paths.scratch], stdout: "1B-blocks Avail\n1000000000000 250000000000\n")
    harness.runner.on("nproc", stdout: "16\n")
    capacity = harness.host.capacity
    capacity.storage_path.should eq(Hotdish::Paths.host)
    capacity.disk_total_bytes.should eq(1000000000000)
    capacity.disk_free_bytes.should eq(400000000000)
    capacity.scratch_free_bytes.should eq(250000000000)
    capacity.cpu_count.should eq(16)
    capacity.memory_total_mb.should eq(16414656 // 1024)
    capacity.vcpus_allocated.should eq(3)
    capacity.memory_allocated_mb.should eq((2097152 + 1048576) // 1024)
    capacity.disk_allocated_virtual_bytes.should eq(8589934592_i64 * 2)
  end

  it "reports the cpu model, system and kernels" do
    harness = SpecSupport::Harness.new
    proc = fake_proc(harness.root)
    harness.host.proc_root = proc
    File.write(File.join(proc, "cpuinfo"), "processor\t: 0\nmodel name\t: AMD EPYC 7443P 24-Core Processor\n")
    Dir.mkdir_p(File.join(proc, "sys", "kernel"))
    File.write(File.join(proc, "sys", "kernel", "osrelease"), "6.8.0-45-generic\n")
    release = File.join(harness.root, "os-release")
    File.write(release, %(PRETTY_NAME="Ubuntu 24.04.1 LTS"\n))
    harness.host.os_release_path = release
    modules = File.join(harness.root, "modules")
    Dir.mkdir_p(File.join(modules, "6.8.0-45-generic"))
    Dir.mkdir_p(File.join(modules, "6.8.0-49-generic"))
    harness.host.kernel_modules_dir = modules
    Dir.mkdir_p(Hotdish::Paths.disks)
    Dir.mkdir_p(Hotdish::Paths.scratch)
    harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: "")
    harness.runner.on("df", stdout: "1B-blocks Avail\n10 5\n")
    harness.runner.on("nproc", stdout: "4\n")
    capacity = harness.host.capacity
    capacity.cpu_model.should eq("AMD EPYC 7443P 24-Core Processor")
    capacity.os_name.should eq("Ubuntu 24.04.1 LTS")
    capacity.kernel_running.should eq("6.8.0-45-generic")
    capacity.kernel_installed.should eq("6.8.0-49-generic")
  end

  it "leaves the facts empty when the files are missing" do
    harness = SpecSupport::Harness.new
    harness.host.proc_root = fake_proc(harness.root)
    harness.host.os_release_path = File.join(harness.root, "nope")
    harness.host.kernel_modules_dir = File.join(harness.root, "nope-dir")
    Dir.mkdir_p(Hotdish::Paths.disks)
    Dir.mkdir_p(Hotdish::Paths.scratch)
    harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: "")
    harness.runner.on("df", stdout: "1B-blocks Avail\n10 5\n")
    harness.runner.on("nproc", stdout: "4\n")
    capacity = harness.host.capacity
    capacity.cpu_model.should be_nil
    capacity.os_name.should be_nil
    capacity.kernel_running.should be_nil
    capacity.kernel_installed.should be_nil
  end

  it "caches virtual sizes by mtime" do
    harness = SpecSupport::Harness.new
    harness.host.proc_root = fake_proc(harness.root)
    Dir.mkdir_p(Hotdish::Paths.disks)
    File.write(Hotdish::Paths.disk("hdl-t3"), "x")
    harness.runner.on("virsh", "-c", "qemu:///system", "list", stdout: "hdl-t3\n")
    harness.runner.on("virsh", "-c", "qemu:///system", "dominfo", stdout: SpecSupport.fixture("local_host/dominfo_running.txt"))
    harness.runner.on("qemu-img", "info", stdout: SpecSupport.fixture("local_host/qemu_img_info.json"))
    harness.runner.on("df", stdout: "1B-blocks Avail\n10 5\n")
    harness.runner.on("nproc", stdout: "4\n")
    harness.host.capacity
    harness.host.capacity
    harness.runner.calls.count { |call| call.command == "qemu-img" }.should eq(1)
  end
end
