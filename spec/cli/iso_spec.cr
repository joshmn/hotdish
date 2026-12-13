require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

record IsoSeen, method : String, path : String, query : String?, body : String, content_type : String?

private def with_iso_panel(&)
  seen = [] of IsoSeen
  received = IO::Memory.new
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end) || ""
    seen << IsoSeen.new(context.request.method, context.request.path, context.request.query, raw, context.request.headers["Content-Type"]?)
    context.response.content_type = "application/json"
    path = context.request.path
    if path.ends_with?("/isos/uploads")
      context.response.status_code = 201
      context.response.print(%({"iso":{"id":5,"name":"x.iso"},"offset":0,"chunk_bytes":4}))
    elsif path == "/api/v1/isos/5/upload"
      received.write(raw.to_slice)
      context.response.print(%({"offset":#{received.size}}))
    elsif path.ends_with?("/upload/finish")
      context.response.print(%({"iso":{"id":5,"name":"x.iso","sha256":"#{Digest::SHA256.hexdigest(received.to_slice)}"}}))
    elsif path == "/api/v1/hosts/pv1/isos"
      context.response.print(%({"isos":[{"id":5,"name":"x.iso","size_bytes":1073741824,"status":"ready","source":"upload","used_by":["inst01"]}]}))
    else
      context.response.status_code = 201 if context.request.method == "POST"
      context.response.print(%({"job_id":9,"ejected":["/var/lib/hotdish/isos/x.iso"],"isos":[]}))
    end
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  ENV["HOTDISH_URL"] = "http://127.0.0.1:#{address.port}"
  ENV["HOTDISH_TOKEN"] = "tok"
  begin
    yield seen, received
  ensure
    ENV.delete("HOTDISH_URL")
    ENV.delete("HOTDISH_TOKEN")
    server.close
  end
end

private def run_cli(argv : Array(String)) : {Int32, String}
  CLISupport.capture { Hotdish::CLI.execute(argv) }
end

describe "hotdish iso" do
  it "uploads a file in chunks and finishes it" do
    path = File.join(SpecSupport.tmpdir, "x.iso")
    File.write(path, "0123456789")
    with_iso_panel do |seen, received|
      code, _ = run_cli(["iso", "upload", path, "--host", "pv1"])
      code.should eq(0)
      String.new(received.to_slice).should eq("0123456789")
      puts_ = seen.select { |request| request.method == "PUT" }
      puts_.map(&.query).should eq(["offset=0", "offset=4", "offset=8"])
      puts_.first.content_type.should eq("application/octet-stream")
      JSON.parse(seen.first.body)["size_bytes"].as_i.should eq(10)
      seen.last.path.should eq("/api/v1/isos/5/upload/finish")
    end
  end

  it "adds by link, lists and deletes with the host's ISO id" do
    with_iso_panel do |seen, _|
      run_cli(["iso", "add", "https://example.com/d.iso", "--host", "pv1", "--checksum", "ab" * 32])[0].should eq(0)
      seen.last.path.should eq("/api/v1/hosts/pv1/isos")
      JSON.parse(seen.last.body)["checksum"].as_s.should eq("ab" * 32)
      code, output = run_cli(["iso", "list", "--host", "pv1"])
      code.should eq(0)
      output.should contain("x.iso")
      output.should contain("1.0 GB")
      output.should contain("inst01")
      run_cli(["iso", "delete", "x.iso", "--host", "pv1", "--yes"])[0].should eq(0)
      seen.last.path.should eq("/api/v1/isos/5/delete")
      run_cli(["iso", "virtio", "--host", "pv1"])[0].should eq(0)
      seen.last.path.should eq("/api/v1/hosts/pv1/isos/virtio")
    end
  end

  it "creates a VM from an ISO and ejects it" do
    with_iso_panel do |seen, _|
      run_cli(["vm", "create", "win01", "--iso", "win11.iso", "--drivers", "virtio-win.iso", "--system", "windows-11", "--firmware", "uefi", "--tpm", "--host", "pv1", "--ram", "8G", "--disk", "80G"])[0].should eq(0)
      seen.last.path.should eq("/api/v1/vms/iso")
      body = JSON.parse(seen.last.body)
      body["iso"].as_s.should eq("win11.iso")
      body["drivers"].as_s.should eq("virtio-win.iso")
      body["system"].as_s.should eq("windows-11")
      body["tpm"].as_bool.should be_true
      body["ram_mb"].as_i.should eq(8192)
      code, output = run_cli(["vm", "eject", "win01"])
      code.should eq(0)
      seen.last.path.should eq("/api/v1/vms/win01/eject-iso")
      output.should contain("ejected x.iso from win01")
    end
  end

  it "sends the firewalls with an ISO install and refuses what it can't set up" do
    with_iso_panel do |seen, _|
      run_cli(["vm", "create", "win01", "--iso", "win11.iso", "--firewall", "web", "--firewall", "office"])[0].should eq(0)
      JSON.parse(seen.last.body)["firewalls"].as_a.map(&.as_s).should eq(["web", "office"])
    end
    expect_raises(Hotdish::CLI::UsageError, /don't go with --iso/) { Hotdish::CLI::Args.vm_create(["web01", "--iso", "a.iso", "--ssh-key", "laptop"]) }
    expect_raises(Hotdish::CLI::UsageError, /don't go with --iso/) { Hotdish::CLI::Args.vm_create(["web01", "--iso", "a.iso", "--private-network", "back"]) }
  end

  it "refuses ISO flags without --iso and --iso with --os" do
    expect_raises(Hotdish::CLI::UsageError, /only go with --iso/) { Hotdish::CLI::Args.vm_create(["web01", "--tpm"]) }
    expect_raises(Hotdish::CLI::UsageError, /not both/) { Hotdish::CLI::Args.vm_create(["web01", "--iso", "a.iso", "--os", "debian-12"]) }
  end
end
