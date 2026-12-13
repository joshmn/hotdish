require "../spec_helper"
require "../../src/hotdish/backups/qcow2_stream"
require "../../src/hotdish/backups/nbd_client"
require "./support/tools"

private alias Stream = Hotdish::Backups::Qcow2Stream
private alias Extent = Hotdish::Backups::Qcow2Stream::Extent
private alias Kind = Hotdish::Backups::Qcow2Stream::Kind

private MB = 1024_i64 * 1024

private def tool(*args : String) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run(args[0], args.to_a[1..], output: output, error: error)
  raise "#{args.join(" ")} failed: #{output}#{error}" unless status.success?
  output.to_s
end

private def have?(*names : String) : Bool
  names.all? { |name| BackupSpecSupport.which(name) }
end

private def write_image(path : String, stream : Stream, &reader : Int64, Bytes -> Nil) : Int64
  last = 0_i64
  File.open(path, "w") { |file| stream.write(file, reader) { |written| last = written } }
  last
end

private def extents_of(path : String) : Array(Extent)
  JSON.parse(tool("qemu-img", "map", "--output=json", "-f", "raw", path)).as_a.map do |entry|
    Extent.new(entry["start"].as_i64, entry["length"].as_i64, entry["data"].as_bool ? Kind::Data : Kind::Zero)
  end
end

describe Hotdish::Backups::Qcow2Stream do
  it "lets data win when a cluster is part data and part zeros" do
    runs = Stream.runs([Extent.new(0_i64, 70_000_i64, Kind::Zero), Extent.new(70_000_i64, 10_i64, Kind::Data), Extent.new(70_010_i64, 200_000_i64, Kind::Zero)], MB, true)
    runs.map { |run| {run.first, run.count, run.kind} }.should eq([{0, 1, Kind::Zero}, {1, 1, Kind::Data}, {2, 3, Kind::Zero}])
  end

  it "leaves zeros out of a full copy" do
    stream = Stream.new(MB, [Extent.new(0_i64, MB, Kind::Zero)], false)
    stream.data_clusters.should eq(0)
    stream.runs.should be_empty
  end

  it "refuses blocks that overlap or run off the disk" do
    expect_raises(Hotdish::Backups::Error, /out of order/) { Stream.new(MB, [Extent.new(0_i64, 10_i64, Kind::Data), Extent.new(5_i64, 10_i64, Kind::Data)], false) }
    expect_raises(Hotdish::Backups::Error, /past the end/) { Stream.new(MB, [Extent.new(0_i64, MB + 1, Kind::Data)], false) }
  end

  if have?("qemu-img")
    it "writes a full copy qemu reads back byte for byte, at exactly the size it promised" do
      dir = SpecSupport.tmpdir
      raw = File.join(dir, "disk.raw")
      File.open(raw, "w") do |file|
        file.truncate(1300 * MB + 512)
        {0_i64, 511 * MB, 700 * MB + 4096, 1300 * MB - 4096}.each do |offset|
          file.seek(offset)
          file.write(Random::Secure.random_bytes(offset == 511 * MB ? 3 * MB : 4608))
        end
      end
      size = File.size(raw).to_i64
      stream = Stream.new(size, extents_of(raw), false)
      path = File.join(dir, "disk.qcow2")
      source = File.open(raw)
      last = write_image(path, stream) { |offset, into| source.seek(offset); source.read_fully(into); nil }
      source.close
      File.size(path).should eq(stream.size)
      last.should eq(stream.size)
      tool("qemu-img", "check", "-f", "qcow2", path)
      tool("qemu-img", "compare", "-f", "raw", "-F", "qcow2", raw, path).should contain("identical")
    end

    it "writes changes that stack on the full copy, with blocks that were zeroed staying zero" do
      dir = SpecSupport.tmpdir
      before = File.join(dir, "before.raw")
      after = File.join(dir, "after.raw")
      content = Random::Secure.random_bytes(8 * MB)
      File.write(before, content)
      changed = content.dup
      changed[MB, MB].fill(0_u8)
      Random::Secure.random_bytes(changed[3 * MB + 100, 5000])
      File.write(after, changed)
      base = File.join(dir, "base.qcow2")
      tool("qemu-img", "convert", "-f", "raw", "-O", "qcow2", before, base)
      stream = Stream.new(8 * MB, [Extent.new(MB, MB, Kind::Zero), Extent.new(3 * MB, 65_536_i64, Kind::Data)], true)
      path = File.join(dir, "changes.qcow2")
      write_image(path, stream) { |offset, into| changed[offset, into.size].copy_to(into); nil }
      stream.data_clusters.should eq(1)
      tool("qemu-img", "check", "-f", "qcow2", path)
      tool("qemu-img", "rebase", "-u", "-f", "qcow2", "-F", "qcow2", "-b", base, path)
      tool("qemu-img", "compare", "-f", "raw", "-F", "qcow2", after, path).should contain("identical")
      tool("qemu-img", "commit", "-q", "-d", "-f", "qcow2", path)
      tool("qemu-img", "compare", "-f", "raw", "-F", "qcow2", after, base).should contain("identical")
    end
  end

  if have?("qemu-img", "qemu-nbd")
    it "reads a disk over an nbd socket and refuses an export that isn't there" do
      dir = File.tempname("hdnbd", nil, dir: "/tmp")
      Dir.mkdir(dir)
      raw = File.join(dir, "disk.raw")
      content = Random::Secure.random_bytes(20 * MB)
      File.write(raw, content)
      socket = File.join(dir, "n.sock")
      server = Process.new("qemu-nbd", ["-r", "-t", "-e", "4", "-f", "raw", "-x", "vda", "-k", socket, raw])
      begin
        100.times { File.exists?(socket) ? break : sleep(50.milliseconds) }
        Hotdish::Backups::NbdClient.open(socket, "vda") do |client|
          client.size.should eq(20 * MB)
          whole = Bytes.new(20 * MB)
          client.read(0_i64, whole)
          (whole == content).should be_true
          part = Bytes.new(1000)
          client.read(12_345_i64, part)
          part.should eq(content[12_345, 1000])
          expect_raises(Hotdish::Backups::Error, /past the end/) { client.read(20 * MB - 1, part) }
        end
        expect_raises(Hotdish::Backups::Error, /refused/) { Hotdish::Backups::NbdClient.open(socket, "nope") { } }
      ensure
        server.terminate
        server.wait
        FileUtils.rm_rf(dir)
      end
    end
  end
end
