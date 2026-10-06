require "../spec_helper"
require "../../src/hotdish/local_host/local_host"
require "../../src/hotdish/remote/pki"

alias Wire = Hotdish::LocalHost::MoveWire

module WireSpec
  record Keys, receiver : Hotdish::HostTypes::MoveKeys, sender : Hotdish::HostTypes::MoveKeys, stranger : Hotdish::HostTypes::MoveKeys

  def self.keys : Keys
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    Hotdish::Paths.etc = File.join(root, "etc")
    Hotdish::Shell.runner = Hotdish::Shell::ProcessRunner.new
    Hotdish::Remote::PKI.ensure_ca
    ca = Hotdish::Remote::PKI.ca_pem
    server = Hotdish::Remote::PKI.issue_pair("receiver", true)
    client = Hotdish::Remote::PKI.issue_pair("sender", false)
    other = Hotdish::Remote::PKI.issue_pair("stranger", false)
    Keys.new(
      Hotdish::HostTypes::MoveKeys.new(ca, server[0], server[1], Hotdish::Remote::PKI.fingerprint(client[0])),
      Hotdish::HostTypes::MoveKeys.new(ca, client[0], client[1], Hotdish::Remote::PKI.fingerprint(server[0])),
      Hotdish::HostTypes::MoveKeys.new(ca, other[0], other[1], Hotdish::Remote::PKI.fingerprint(server[0]))
    )
  end

  def self.port : Int32
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    port
  end

  def self.receive(keys : Keys, port : Int32, path : String?, bytes : Int64, purpose : String = "disk", token : String = "good-token", wait : Int32 = 5) : Channel(Hotdish::HostTypes::MoveTransfer | Exception)
    result = Channel(Hotdish::HostTypes::MoveTransfer | Exception).new(1)
    request = Hotdish::HostTypes::MoveReceive.new("app1", purpose, token, keys.receiver, port, wait, bytes)
    spawn do
      outcome = begin
        Wire.receive(request, path, Hotdish::Jobs::MemoryReporter.new)
      rescue error
        error
      end
      result.send(outcome)
    end
    Fiber.yield
    result
  end

  def self.send(keys : Hotdish::HostTypes::MoveKeys, port : Int32, path : String?, purpose : String = "disk", token : String = "good-token", connect : Int32 = 3) : Hotdish::HostTypes::MoveTransfer
    request = Hotdish::HostTypes::MoveSend.new("app1", purpose, token, keys, ["127.0.0.1"], port, path, 1, connect)
    Wire.send(request, Hotdish::Jobs::MemoryReporter.new)
  end

  def self.files(dir : String) : Array(Hotdish::HostTypes::MoveFile)
    main = disk(dir)
    data = File.join(dir, "app1_data.qcow2")
    File.write(data, Bytes.new(2 << 20) { |index| (index % 13).to_u8 })
    overlay = File.join(dir, "app1_data.qcow2.hd-20261201T120000Z")
    File.write(overlay, "overlay bytes")
    [
      Hotdish::HostTypes::MoveFile.new("app1.qcow2", main, File.size(main).to_i64, 1_i64, "qcow2", "vda"),
      Hotdish::HostTypes::MoveFile.new("app1_data.qcow2", data, File.size(data).to_i64, 1_i64, "qcow2", "vdb", nil, false),
      Hotdish::HostTypes::MoveFile.new("app1_data.qcow2.hd-20261201T120000Z", overlay, File.size(overlay).to_i64, 1_i64, "qcow2", "vdb", "app1_data.qcow2"),
    ]
  end

  def self.receive_files(request : Hotdish::HostTypes::MoveReceive, paths : Array(String)) : Channel(Hotdish::HostTypes::MoveTransfer | Exception)
    result = Channel(Hotdish::HostTypes::MoveTransfer | Exception).new(1)
    spawn do
      outcome = begin
        Wire.receive(request, nil, Hotdish::Jobs::MemoryReporter.new, paths)
      rescue error
        error
      end
      result.send(outcome)
    end
    Fiber.yield
    result
  end

  def self.disk(dir : String) : String
    path = File.join(dir, "app1.qcow2")
    File.open(path, "w") do |file|
      file.write(Bytes.new(3 << 20) { |index| (index % 251).to_u8 })
      file.write(Bytes.new(4 << 20, 0_u8))
      file.write("tail".to_slice)
    end
    path
  end
end

describe Hotdish::LocalHost::MoveWire do
  before_each do
    Wire.listen_host = "127.0.0.1"
  end

  after_each do
    Wire.listen_host = "0.0.0.0"
    Hotdish::Shell.runner = Hotdish::Shell::ProcessRunner.new
  end

  it "copies a disk over mutual tls and both sides agree on the checksum" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    source = WireSpec.disk(dir)
    target = File.join(dir, "landed.qcow2")
    size = File.size(source).to_i64
    port = WireSpec.port
    landed = WireSpec.receive(keys, port, target, size)
    sent = WireSpec.send(keys.sender, port, source)
    received = landed.receive.as(Hotdish::HostTypes::MoveTransfer)
    sent.bytes.should eq(size)
    received.bytes.should eq(size)
    received.sha256.should eq(sent.sha256)
    sent.sha256.should eq(Digest::SHA256.hexdigest(File.read(source)))
    File.read(target).should eq(File.read(source))
    sent.address.should eq("127.0.0.1")
    Wire.receiving?("app1").should be_false
  end

  it "measures the link without writing anything" do
    keys = WireSpec.keys
    port = WireSpec.port
    landed = WireSpec.receive(keys, port, nil, 0_i64, purpose: "probe")
    sent = WireSpec.send(keys.sender, port, nil, purpose: "probe")
    received = landed.receive.as(Hotdish::HostTypes::MoveTransfer)
    sent.bytes.should be > 0
    received.bytes.should eq(sent.bytes)
    sent.rate.should be > 0
  end

  it "turns away a sender without the move's token and keeps waiting for the right one" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    source = WireSpec.disk(dir)
    target = File.join(dir, "landed.qcow2")
    port = WireSpec.port
    landed = WireSpec.receive(keys, port, target, File.size(source).to_i64)
    expect_raises(Hotdish::Host::Error, /token isn't for this move/) { WireSpec.send(keys.sender, port, source, token: "stolen") }
    WireSpec.send(keys.sender, port, source).bytes.should eq(File.size(source))
    landed.receive.should be_a(Hotdish::HostTypes::MoveTransfer)
  end

  it "turns away a certificate from the same panel that wasn't made for this move" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    source = WireSpec.disk(dir)
    target = File.join(dir, "landed.qcow2")
    port = WireSpec.port
    landed = WireSpec.receive(keys, port, target, File.size(source).to_i64, wait: 2)
    expect_raises(Hotdish::Host::Error) { WireSpec.send(keys.stranger, port, source, connect: 1) }
    outcome = landed.receive
    outcome.should be_a(Hotdish::Host::Error)
    outcome.as(Exception).message.to_s.should contain("didn't connect within 2 seconds")
    File.exists?(target).should be_false
  end

  it "refuses a disk of a different size than the panel expected" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    source = WireSpec.disk(dir)
    target = File.join(dir, "landed.qcow2")
    port = WireSpec.port
    landed = WireSpec.receive(keys, port, target, 42_i64)
    expect_raises(Hotdish::Host::Error, /panel said 42/) { WireSpec.send(keys.sender, port, source) }
    landed.receive.as(Exception).message.to_s.should contain("panel said 42")
    File.exists?(target).should be_false
  end

  it "copies every disk file over one connection, each with its own checksum" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    files = WireSpec.files(dir)
    staged = files.map { |file| File.join(dir, "landed-#{file.name}") }
    port = WireSpec.port
    request = Hotdish::HostTypes::MoveReceive.new("app1", "disk", "good-token", keys.receiver, port, 5, files.sum(0_i64, &.bytes), files)
    landed = WireSpec.receive_files(request, staged)
    sent = Wire.send(Hotdish::HostTypes::MoveSend.new("app1", "disk", "good-token", keys.sender, ["127.0.0.1"], port, nil, 1, 3, files), Hotdish::Jobs::MemoryReporter.new)
    received = landed.receive.as(Hotdish::HostTypes::MoveTransfer)
    sent.files.map(&.name).should eq(files.map(&.name))
    received.files.should eq(sent.files)
    sent.bytes.should eq(files.sum(0_i64, &.bytes))
    files.each_with_index do |file, index|
      sent.files[index].sha256.should eq(Digest::SHA256.hexdigest(File.read(file.path)))
      File.read(staged[index]).should eq(File.read(file.path))
    end
  end

  it "refuses a file whose size isn't what the panel said and removes what already landed" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    files = WireSpec.files(dir)
    staged = files.map { |file| File.join(dir, "landed-#{file.name}") }
    expected = files.map_with_index { |file, index| index == 1 ? file.copy_with(bytes: 7_i64) : file }
    port = WireSpec.port
    request = Hotdish::HostTypes::MoveReceive.new("app1", "disk", "good-token", keys.receiver, port, 5, 0_i64, expected)
    landed = WireSpec.receive_files(request, staged)
    expect_raises(Hotdish::Host::Error, /app1_data.qcow2 is #{files[1].bytes} bytes but the panel said 7/) do
      Wire.send(Hotdish::HostTypes::MoveSend.new("app1", "disk", "good-token", keys.sender, ["127.0.0.1"], port, nil, 1, 3, files), Hotdish::Jobs::MemoryReporter.new)
    end
    landed.receive.should be_a(Hotdish::Host::Error)
    staged.each { |path| File.exists?(path).should be_false }
  end

  it "refuses a file that changed size since the move was planned" do
    keys = WireSpec.keys
    dir = SpecSupport.tmpdir
    files = WireSpec.files(dir)
    File.write(files[2].path, "grew", mode: "a")
    port = WireSpec.port
    request = Hotdish::HostTypes::MoveReceive.new("app1", "disk", "good-token", keys.receiver, port, 2, 0_i64, files)
    landed = WireSpec.receive_files(request, files.map { |file| File.join(dir, "landed-#{file.name}") })
    expect_raises(Hotdish::Host::Error, /app1_data.qcow2.hd-20261201T120000Z changed since the move was planned: it was #{files[2].bytes} bytes and is #{files[2].bytes + 4} bytes now/) do
      Wire.send(Hotdish::HostTypes::MoveSend.new("app1", "disk", "good-token", keys.sender, ["127.0.0.1"], port, nil, 1, 3, files), Hotdish::Jobs::MemoryReporter.new)
    end
    landed.receive.should be_a(Exception)
  end

  it "refuses a second copy of the same vm at once" do
    keys = WireSpec.keys
    port = WireSpec.port
    first = WireSpec.receive(keys, port, nil, 0_i64, purpose: "probe", wait: 1)
    second = WireSpec.receive(keys, WireSpec.port, nil, 0_i64, purpose: "probe", wait: 1)
    second.receive.as(Exception).message.to_s.should contain("already taking a copy of app1")
    first.receive.should be_a(Exception)
  end
end
