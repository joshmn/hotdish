require "../spec_helper"
require "../../src/hotdish/backups/service"
require "../../src/hotdish/backups/scheduler"
require "./support/fake_s3"
require "./support/stubs"

module ChainSupport
  DAY = 86_400_i64

  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("josh", "127.0.0.1")
  end

  def self.setup(chains : Bool = true) : BackupSpecSupport::StubHost
    BackupSpecSupport.reset
    host = BackupSpecSupport::StubHost.new(1_i64, "local")
    host.chains = chains
    Hotdish::Hosts.register(host)
    BackupSpecSupport.configure_s3
    Hotdish::Settings.set("backup.full_every_days", "7")
    host
  end

  def self.manifest(vm : String, sha : String, size : Int64, checkpoint : String?, parent : Hotdish::HostTypes::ChainParent? = nil, virtual : Int64 = 1000_i64, disks : Array(Hotdish::Backups::Manifest::DiskEntry) = [] of Hotdish::Backups::Manifest::DiskEntry) : Hotdish::Backups::Manifest
    Hotdish::Backups::Manifest.new(parent ? 2 : 1, "x", vm, "2026-12-01T03:00:00Z", nil, nil, nil, "disk.qcow2.zst.age", size, sha, virtual, size * 2, "zstd", "age", "age1", {} of String => String,
      !parent.nil?, checkpoint, parent.try(&.object_prefix), parent.try(&.checkpoint), parent.try(&.pieces) || [] of Hotdish::HostTypes::ChainPiece, disks)
  end

  def self.disk(name : String, sha : String) : Hotdish::Backups::Manifest::DiskEntry
    Hotdish::Backups::Manifest::DiskEntry.new(name, "vdb", "disk-#{name}.qcow2.zst.age", 40_i64, sha, 2000_i64, 80_i64)
  end

  def self.parent_of(id : Int64) : Hotdish::HostTypes::ChainParent
    row = Hotdish::Backups::Store.backup(id).not_nil!
    members = Hotdish::Backups::Store.chain_of(row).not_nil!
    pieces = members.map { |member| Hotdish::Backups::Chain.piece(member) }
    Hotdish::HostTypes::ChainParent.new(row.object_prefix, row.checkpoint.not_nil!, pieces.last.virtual_size, members.first.started_at, pieces)
  end

  def self.record(vm_id : Int64, at : Int64, parent : Int64? = nil, host_id : Int64 = 1_i64, checkpoint : Bool = true, name : String = "web01", virtual : Int64 = 1000_i64, disks : Array(Hotdish::Backups::Manifest::DiskEntry) = [] of Hotdish::Backups::Manifest::DiskEntry) : Int64
    id = Hotdish::Backups::Store.insert_backup(host_id, vm_id, name, "scheduled", "pending-#{Random::Secure.hex(4)}")
    prefix = Hotdish::Backups::Naming.object_prefix("hotdish", name, Time.unix(at), id)
    sha = Digest::SHA256.hexdigest(prefix)
    size = 100_i64 + id
    made = checkpoint ? Hotdish::Backups::Naming.checkpoint_name(prefix) : nil
    text = manifest(name, sha, size, made, parent.try { |pid| parent_of(pid) }, virtual, disks).to_text
    Hotdish.db.writer.exec("UPDATE backups SET object_prefix = ?, status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = ?, started_at = ?, finished_at = ? WHERE id = ?", prefix, text, sha, size, at, at + 60, id)
    Hotdish::Backups::Store.link(id)
    id
  end

  def self.vm(vm_id : Int64) : Hotdish::VMs::VM
    Hotdish::VMs::Repo.find?(vm_id).not_nil!
  end

  def self.row(id : Int64) : Hotdish::Backups::Backup
    Hotdish::Backups::Store.backup(id).not_nil!
  end
end

describe Hotdish::Backups::Manifest do
  it "reads a manifest from before incremental backups as a full backup" do
    text = %({"version":1,"hotdish_version":"0.9.0","vm_name":"web01","created_at":"2026-01-01T00:00:00Z","ip":"10.0.0.5","image":"ubuntu-24.04","script":null,"disk_object":"disk.qcow2.zst.age","size_bytes":10,"sha256":"#{"0" * 64}","source_disk_virtual_size":100,"source_disk_bytes":50,"compression":"zstd","encryption":"age","age_recipient":"age1","extra":{}})
    manifest = Hotdish::Backups::Manifest.parse(text)
    manifest.full?.should be_true
    manifest.incremental.should be_false
    manifest.checkpoint.should be_nil
    manifest.chain.should be_empty
    manifest.chain_ok?("hotdish/web01/20260101T000000Z-1/").should be_true
  end

  it "writes version 2 with the chain for an incremental and version 1 for a full" do
    piece = Hotdish::HostTypes::ChainPiece.new("hotdish/web01/20261201T030000Z-1/", "a" * 64, 10_i64, 100_i64, 50_i64)
    parent = Hotdish::HostTypes::ChainParent.new(piece.object_prefix, "hotdish-20261201T030000Z-1", 100_i64, 0_i64, [piece])
    incremental = ChainSupport.manifest("web01", "b" * 64, 5_i64, "hotdish-20261202T030000Z-2", parent)
    parsed = Hotdish::Backups::Manifest.parse(incremental.to_text)
    parsed.version.should eq(2)
    parsed.incremental.should be_true
    parsed.parent.should eq(piece.object_prefix)
    parsed.parent_checkpoint.should eq("hotdish-20261201T030000Z-1")
    parsed.chain.should eq([piece])
    parsed.chain_ok?("hotdish/web01/20261202T030000Z-2/").should be_true
    parsed.chain_ok?(piece.object_prefix).should be_false
    ChainSupport.manifest("web01", "c" * 64, 5_i64, "hotdish-20261201T030000Z-1").version.should eq(1)
  end

  it "rejects an incremental whose chain doesn't end at its parent" do
    piece = Hotdish::HostTypes::ChainPiece.new("hotdish/web01/20261201T030000Z-1/", "a" * 64, 10_i64, 100_i64, 50_i64)
    parent = Hotdish::HostTypes::ChainParent.new("hotdish/web01/20261201T040000Z-9/", "hotdish-20261201T040000Z-9", 100_i64, 0_i64, [piece])
    ChainSupport.manifest("web01", "b" * 64, 5_i64, nil, parent).chain_ok?("hotdish/web01/20261202T030000Z-2/").should be_false
  end
end

describe Hotdish::Backups::Naming do
  it "names checkpoints after the backup folder" do
    Hotdish::Backups::Naming.checkpoint_name("hotdish/web01/20261201T030000Z-17/").should eq("hotdish-20261201T030000Z-17")
    Hotdish::Backups::Naming.ours?("hotdish-20261201T030000Z-17").should be_true
    Hotdish::Backups::Naming.ours?("nightly").should be_false
    expect_raises(Hotdish::Backups::Error) { Hotdish::Backups::Naming.checkpoint_name("hotdish/web01/") }
  end
end

describe "backup chains on the panel" do
  it "links an incremental to its parent and walks the chain full first" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - 3 * ChainSupport::DAY)
    one = ChainSupport.record(vm_id, now - 2 * ChainSupport::DAY, full)
    two = ChainSupport.record(vm_id, now - ChainSupport::DAY, one)
    ChainSupport.row(full).full?.should be_true
    ChainSupport.row(two).incremental.should be_true
    ChainSupport.row(two).parent_id.should eq(one)
    Hotdish::Backups::Store.chain_of(ChainSupport.row(two)).not_nil!.map(&.id).should eq([full, one, two])
    Hotdish::Backups::Chain.earlier_pieces(ChainSupport.row(two)).map(&.object_prefix).should eq([ChainSupport.row(full).object_prefix, ChainSupport.row(one).object_prefix])
    Hotdish::Backups::Chain.earlier_pieces(ChainSupport.row(full)).should be_empty
    Hotdish::Backups::Store.dependents(one).map(&.id).should eq([two])
  end

  it "marks an incremental failed when the panel doesn't know the backup it builds on" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - ChainSupport::DAY)
    Hotdish::Backups::Store.mark_pruned(full)
    orphan = ChainSupport.record(vm_id, now, full)
    row = ChainSupport.row(orphan)
    row.status.should eq("failed")
    row.error.not_nil!.should contain("can't be restored")
  end

  it "carries each backup's extra disks through the chain and checks them when linking" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - 2 * ChainSupport::DAY, disks: [ChainSupport.disk("data", "1" * 64)])
    one = ChainSupport.record(vm_id, now - ChainSupport::DAY, full, disks: [ChainSupport.disk("data", "2" * 64)])
    ChainSupport.row(one).status.should eq("succeeded")
    pieces = Hotdish::Backups::Chain.earlier_pieces(ChainSupport.row(one))
    pieces.size.should eq(1)
    pieces.first.disks.map(&.name).should eq(["data"])
    pieces.first.disks.first.sha256.should eq("1" * 64)
    pieces.first.disks.first.size_bytes.should eq(40)

    parent = ChainSupport.parent_of(one)
    forged = parent.copy_with(pieces: parent.pieces.map { |piece| piece.copy_with(disks: piece.disks.map(&.copy_with(sha256: "f" * 64))) })
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261203T030000Z-98/")
    text = ChainSupport.manifest("web01", "e" * 64, 5_i64, "hotdish-20261203T030000Z-98", forged, disks: [ChainSupport.disk("data", "3" * 64)]).to_text
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 5 WHERE id = ?", text, "e" * 64, id)
    Hotdish::Backups::Store.link(id).should be_false
    ChainSupport.row(id).error.not_nil!.should contain("differs from the panel's")

    other = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261203T040000Z-97/")
    text = ChainSupport.manifest("web01", "d" * 64, 5_i64, "hotdish-20261203T040000Z-97", parent, disks: [ChainSupport.disk("logs", "4" * 64)]).to_text
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 5 WHERE id = ?", text, "d" * 64, other)
    Hotdish::Backups::Store.link(other).should be_false
    ChainSupport.row(other).error.not_nil!.should contain("extra disks differ from the ones in the backups it builds on")
  end

  it "marks an incremental failed when its record of earlier backups disagrees with the panel" do
    ChainSupport.setup
    vm_id = BackupSpecSupport.add_vm("web01")
    now = Time.utc.to_unix
    full = ChainSupport.record(vm_id, now - ChainSupport::DAY)
    parent = ChainSupport.parent_of(full)
    forged = parent.copy_with(pieces: [parent.pieces.first.copy_with(sha256: "f" * 64)])
    id = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261203T030000Z-99/")
    text = ChainSupport.manifest("web01", "e" * 64, 5_i64, "hotdish-20261203T030000Z-99", forged).to_text
    Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', manifest = ?, sha256 = ?, size_bytes = 5 WHERE id = ?", text, "e" * 64, id)
    Hotdish::Backups::Store.link(id).should be_false
    ChainSupport.row(id).status.should eq("failed")
  end

  describe "planning the next backup" do
    it "asks for a full backup with a checkpoint when there's nothing to build on" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      plan = Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!
      plan.checkpoints.should be_true
      plan.parent.should be_nil
    end

    it "builds on the latest backup while the full one is younger than the setting" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      now = Time.utc
      full = ChainSupport.record(vm.id, now.to_unix - 2 * ChainSupport::DAY)
      one = ChainSupport.record(vm.id, now.to_unix - ChainSupport::DAY, full)
      parent = Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id), now).not_nil!.parent.not_nil!
      parent.object_prefix.should eq(ChainSupport.row(one).object_prefix)
      parent.checkpoint.should eq(ChainSupport.row(one).checkpoint)
      parent.pieces.map(&.object_prefix).should eq([ChainSupport.row(full).object_prefix, ChainSupport.row(one).object_prefix])
      parent.full_at.should eq(ChainSupport.row(full).started_at)
    end

    it "starts a new full backup once the last full one is as old as the setting" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      now = Time.utc
      full = ChainSupport.record(vm.id, now.to_unix - 7 * ChainSupport::DAY)
      ChainSupport.record(vm.id, now.to_unix - ChainSupport::DAY, full)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id), now).not_nil!.parent.should be_nil
      Hotdish::Settings.set("backup.full_every_days", "8")
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id), now).not_nil!.parent.should_not be_nil
    end

    it "uses the schedule's own number over the default, and 0 turns checkpoints off" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      Hotdish::Backups::Service.update_schedule(vm.id, "daily", 3, 0, 7, 4, 30, ChainSupport.actor, 0)
      schedule = Hotdish::Backups::Store.schedule(vm.id)
      schedule.full_every_days.should eq(0)
      plan = Hotdish::Backups::Chain.plan(vm, host, schedule).not_nil!
      plan.checkpoints.should be_false
      plan.parent.should be_nil
      Hotdish::Backups::Service.update_schedule(vm.id, "daily", 3, 0, 7, 4, 30, ChainSupport.actor)
      Hotdish::Backups::Store.schedule(vm.id).full_every_days.should eq(0)
      Hotdish::Backups::Service.update_schedule(vm.id, "daily", 3, 0, 7, 4, 30, ChainSupport.actor, nil)
      Hotdish::Backups::Store.schedule(vm.id).full_every.should eq(7)
      expect_raises(Hotdish::Backups::ValidationError, /has to be 0 to 90 days/) do
        Hotdish::Backups::Service.update_schedule(vm.id, "daily", 3, 0, 7, 4, 30, ChainSupport.actor, 91)
      end
    end

    it "sends no plan to a host whose agent can't take incremental backups" do
      host = ChainSupport.setup(chains: false)
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).should be_nil
    end

    it "takes a full backup after the vm moved to another host" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      rack = BackupSpecSupport.add_host("rack")
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY, host_id: rack)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should be_nil
    end

    it "takes a full backup after anything that resets the chain" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      at = Time.utc.to_unix - ChainSupport::DAY
      ChainSupport.record(vm.id, at)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should_not be_nil
      Hotdish::Backups::ChainReset.mark(vm.id, "snapshot taken", at + 10)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should be_nil
      ChainSupport.record(vm.id, at + 20)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should_not be_nil
    end

    it "takes a full backup when the latest backup has no checkpoint, like every backup from before this" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY, checkpoint: false)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should be_nil
    end

    it "takes a full backup when a backup in the chain is being deleted" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      full = ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      Hotdish.db.writer.exec("INSERT INTO jobs (kind, host_id, actor, status, params) VALUES ('backup_delete', 1, 'josh', 'queued', ?)", {"backup_id" => full.to_s}.to_json)
      Hotdish::Backups::Chain.plan(vm, host, Hotdish::Backups::Store.schedule(vm.id)).not_nil!.parent.should be_nil
    end
  end

  describe "backup_now" do
    it "sends the plan, notes the parent while running and links the incremental the host made" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      full = ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      host.results << ->(request : Hotdish::HostTypes::BackupRequest) do
        parent = request.chain.not_nil!.parent.not_nil!
        sha = "d" * 64
        text = ChainSupport.manifest("web01", sha, 7_i64, Hotdish::Backups::Naming.checkpoint_name(request.object_prefix), parent).to_text
        Hotdish::HostTypes::BackupResult.new(request.object_prefix, 7_i64, sha, 10_i64, text)
      end
      Hotdish::Backups::Service.backup_now(vm, ChainSupport.actor)
      BackupSpecSupport.wait_idle
      request = host.backups.first
      request.chain.not_nil!.parent.not_nil!.object_prefix.should eq(ChainSupport.row(full).object_prefix)
      latest = Hotdish::Backups::Store.latest_success(vm.id).not_nil!
      latest.incremental.should be_true
      latest.parent_id.should eq(full)
      latest.checkpoint.should eq(Hotdish::Backups::Naming.checkpoint_name(latest.object_prefix))
    end

    it "records a full backup when the host fell back to one" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      host.results << ->(request : Hotdish::HostTypes::BackupRequest) do
        sha = "d" * 64
        text = ChainSupport.manifest("web01", sha, 7_i64, Hotdish::Backups::Naming.checkpoint_name(request.object_prefix)).to_text
        Hotdish::HostTypes::BackupResult.new(request.object_prefix, 7_i64, sha, 10_i64, text)
      end
      Hotdish::Backups::Service.backup_now(vm, ChainSupport.actor)
      BackupSpecSupport.wait_idle
      latest = Hotdish::Backups::Store.latest_success(vm.id).not_nil!
      latest.full?.should be_true
      latest.parent_id.should be_nil
    end

    it "takes plain full backups on an old agent, with no error" do
      host = ChainSupport.setup(chains: false)
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY)
      job_id = Hotdish::Backups::Service.backup_now(vm, ChainSupport.actor)
      BackupSpecSupport.wait_idle
      host.backups.first.chain.should be_nil
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish::Backups::Store.latest_success(vm.id).not_nil!.full?.should be_true
    end
  end

  describe "restoring" do
    it "sends every earlier backup in order, full first, for a restore in place" do
      host = ChainSupport.setup
      vm_id = BackupSpecSupport.add_vm("web01")
      Hotdish.db.writer.exec("UPDATE vms SET protected = 0 WHERE id = ?", vm_id)
      now = Time.utc.to_unix
      full = ChainSupport.record(vm_id, now - 3 * ChainSupport::DAY)
      one = ChainSupport.record(vm_id, now - 2 * ChainSupport::DAY, full)
      two = ChainSupport.record(vm_id, now - ChainSupport::DAY, one)
      Hotdish::Backups::Service.restore(two, "in_place", "web01", nil, ChainSupport.actor)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.object_prefix.should eq(ChainSupport.row(two).object_prefix)
      request.chain.map(&.object_prefix).should eq([ChainSupport.row(full).object_prefix, ChainSupport.row(one).object_prefix])
      request.chain.map(&.sha256).should eq([ChainSupport.row(full).sha256, ChainSupport.row(one).sha256])
      request.expected_sha256.should eq(ChainSupport.row(two).sha256)
      Hotdish::Backups::ChainReset.at(vm_id).not_nil![1].should eq("restored in place")
    end

    it "restores a full backup the old way, with no chain" do
      host = ChainSupport.setup(chains: false)
      vm_id = BackupSpecSupport.add_vm("web01")
      full = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY)
      Hotdish::Backups::Service.restore(full, "new", nil, "web01-copy", ChainSupport.actor)
      BackupSpecSupport.wait_idle
      host.restores.first.chain.should be_empty
    end

    it "refuses to restore an incremental on a host whose agent can't, before making anything" do
      host = ChainSupport.setup
      vm_id = BackupSpecSupport.add_vm("web01")
      full = ChainSupport.record(vm_id, Time.utc.to_unix - 2 * ChainSupport::DAY)
      one = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY, full)
      host.chains = false
      expect_raises(Hotdish::Backups::Unavailable, /too old to restore a backup that builds on earlier backups/) do
        Hotdish::Backups::Service.restore(one, "new", nil, "web01-copy", ChainSupport.actor)
      end
      Hotdish::VMs::Repo.find_by_name?("web01-copy").should be_nil
    end

    it "makes a download link for every piece when restoring on another host" do
      local = ChainSupport.setup
      rack_id = BackupSpecSupport.add_host("rack")
      rack = BackupSpecSupport::StubHost.new(rack_id, "rack")
      rack.chains = true
      rack.arch = Hotdish.db.reader.query_one("SELECT arch FROM images WHERE id = 1", as: String)
      Hotdish::Hosts.register(rack)
      vm_id = BackupSpecSupport.add_vm("web01")
      full = ChainSupport.record(vm_id, Time.utc.to_unix - 2 * ChainSupport::DAY)
      one = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY, full)
      Hotdish::Backups::Service.restore(one, "new", nil, "web01-copy", ChainSupport.actor, rack_id)
      BackupSpecSupport.wait_idle
      local.restores.should be_empty
      request = rack.restores.first
      request.s3.should be_nil
      urls = request.urls.not_nil!
      urls.pieces.keys.should eq([ChainSupport.row(full).object_prefix])
      urls.pieces.values.first.should contain("#{ChainSupport.row(full).object_prefix}disk.qcow2.zst.age?")
      urls.secrets.should contain(urls.pieces.values.first)
    end

    it "makes a download link for every extra disk in every piece when restoring on another host" do
      ChainSupport.setup
      rack_id = BackupSpecSupport.add_host("rack")
      rack = BackupSpecSupport::StubHost.new(rack_id, "rack")
      rack.chains = true
      rack.arch = Hotdish.db.reader.query_one("SELECT arch FROM images WHERE id = 1", as: String)
      Hotdish::Hosts.register(rack)
      vm_id = BackupSpecSupport.add_vm("web01")
      full = ChainSupport.record(vm_id, Time.utc.to_unix - 2 * ChainSupport::DAY, disks: [ChainSupport.disk("data", "1" * 64)])
      one = ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY, full, disks: [ChainSupport.disk("data", "2" * 64)])
      Hotdish::Backups::Service.restore(one, "new", nil, "web01-copy", ChainSupport.actor, rack_id)
      BackupSpecSupport.wait_idle
      request = rack.restores.first
      request.data_disks.map(&.name).should eq(["data"])
      request.chain.first.disks.map(&.sha256).should eq(["1" * 64])
      urls = request.urls.not_nil!
      prefix = ChainSupport.row(full).object_prefix
      urls.objects.keys.should contain("disk-data.qcow2.zst.age")
      urls.piece_objects[prefix]["disk-data.qcow2.zst.age"].should contain("#{prefix}disk-data.qcow2.zst.age?")
      urls.secrets.should contain(urls.piece_objects[prefix]["disk-data.qcow2.zst.age"])
    end

    it "tests the whole chain in a restore drill" do
      host = ChainSupport.setup
      vm = ChainSupport.vm(BackupSpecSupport.add_vm("web01"))
      full = ChainSupport.record(vm.id, Time.utc.to_unix - 2 * ChainSupport::DAY)
      one = ChainSupport.record(vm.id, Time.utc.to_unix - ChainSupport::DAY, full)
      Hotdish::Backups::Service.run_drill(vm)
      BackupSpecSupport.wait_idle
      request = host.restores.first
      request.mode.drill?.should be_true
      request.object_prefix.should eq(ChainSupport.row(one).object_prefix)
      request.chain.map(&.object_prefix).should eq([ChainSupport.row(full).object_prefix])
    end
  end

  describe "retention" do
    it "keeps every backup a kept backup builds on and deletes newest first" do
      entries = [] of Hotdish::Backups::Retention::Entry
      base = Time.utc(2026, 11, 1, 3, 0, 0)
      parents = {} of Int64 => Int64?
      (1..10).each do |n|
        entries << Hotdish::Backups::Retention::Entry.new(n.to_i64, base + n.days)
        parents[n.to_i64] = n == 1 || n == 6 ? nil : (n - 1).to_i64
      end
      kept = Set{10_i64, 4_i64}
      doomed = Hotdish::Backups::Retention.prune_with_chains(entries, kept, parents)
      doomed.should eq([5_i64])
      Hotdish::Backups::Retention.prune_with_chains(entries, Set{10_i64}, parents).should eq([5_i64, 4_i64, 3_i64, 2_i64, 1_i64])
    end

    it "never prunes a backup that a kept or running backup needs" do
      ChainSupport.setup
      vm_id = BackupSpecSupport.add_vm("web01")
      Hotdish::Backups::Store.save_schedule(Hotdish::Backups::Schedule.new(vm_id, "daily", 3, 0, 1, 0, 30))
      now = Time.utc.to_unix
      full = ChainSupport.record(vm_id, now - 3 * ChainSupport::DAY)
      one = ChainSupport.record(vm_id, now - 2 * ChainSupport::DAY, full)
      two = ChainSupport.record(vm_id, now - ChainSupport::DAY, one)
      Hotdish::Backups::Pruner.run(vm_id, "web01", Hotdish::Jobs::MemoryReporter.new)
      [full, one, two].each { |id| ChainSupport.row(id).status.should eq("succeeded") }
      lone = ChainSupport.record(vm_id, now - 10 * ChainSupport::DAY)
      fresh = ChainSupport.record(vm_id, now)
      running = Hotdish::Backups::Store.insert_backup(1_i64, vm_id, "web01", "scheduled", "hotdish/web01/20261203T030000Z-777/")
      Hotdish.db.writer.exec("UPDATE backups SET parent_id = ? WHERE id = ?", two, running)
      entries = Hotdish::Backups::Store.succeeded(vm_id).map { |backup| Hotdish::Backups::Retention::Entry.new(backup.id, backup.started_time) }
      doomed = Hotdish::Backups::Pruner.doomed(vm_id, entries, Hotdish::Backups::Store.schedule(vm_id))
      doomed.should eq([lone])
      fresh.should_not eq(lone)
    end

    it "refuses to delete a backup that later backups build on" do
      ChainSupport.setup
      vm_id = BackupSpecSupport.add_vm("web01")
      full = ChainSupport.record(vm_id, Time.utc.to_unix - 2 * ChainSupport::DAY)
      ChainSupport.record(vm_id, Time.utc.to_unix - ChainSupport::DAY, full)
      fake = FakeS3.new
      expect_raises(Hotdish::Backups::Error, /1 later backup builds on this one/) do
        Hotdish::Backups::Pruner.delete(Hotdish::S3::Client.new(fake.target), ChainSupport.row(full), Hotdish::Jobs::MemoryReporter.new)
      end
      ChainSupport.row(full).status.should eq("succeeded")
      fake.close
    end
  end
end
