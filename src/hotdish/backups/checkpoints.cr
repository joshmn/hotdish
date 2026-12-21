require "json"
require "file_utils"
require "./backups"
require "./naming"
require "./virsh"
require "./domain_xml"

module Hotdish
  module Backups
    module Checkpoints
      Log = ::Log.for("backups.checkpoints")

      MAX_PIECES = 60

      record DiskState, name : String, target : String, path : String, virtual_size : Int64 do
        include JSON::Serializable
      end

      record State,
        vm_name : String,
        checkpoint : String,
        object_prefix : String,
        disk_path : String,
        virtual_size : Int64,
        full_at : Int64,
        pieces : Array(HostTypes::ChainPiece),
        disks : Array(DiskState) = [] of DiskState,
        destinations : Array(Int64) = [0_i64] do
        include JSON::Serializable

        def parent : HostTypes::ChainParent
          HostTypes::ChainParent.new(object_prefix, checkpoint, virtual_size, full_at, pieces)
        end
      end

      record Decision, parent : HostTypes::ChainParent?, checkpoint : String?

      def self.directory : String
        File.join(Paths.host, "checkpoints")
      end

      def self.state_path(vm_name : String) : String
        raise Error.new("#{vm_name.inspect} isn't a valid VM name") unless vm_name.matches?(/\A[a-z0-9][a-z0-9-]{0,62}\z/)
        File.join(directory, "#{vm_name}.json")
      end

      def self.load(vm_name : String) : State?
        path = state_path(vm_name)
        return nil unless File.exists?(path)
        state = State.from_json(File.read(path))
        state.vm_name == vm_name ? state : nil
      rescue JSON::ParseException | JSON::SerializableError | File::Error
        nil
      end

      def self.save(state : State) : Nil
        Dir.mkdir_p(directory)
        path = state_path(state.vm_name)
        temp = "#{path}.tmp"
        File.write(temp, state.to_json, perm: 0o600)
        File.rename(temp, path)
      end

      def self.forget(vm_name : String) : Nil
        File.delete?(state_path(vm_name))
      rescue File::Error | Error
      end

      def self.ours(vm_name : String) : Array(String)?
        Virsh.checkpoints(vm_name).try(&.select { |name| Naming.ours?(name) })
      end

      def self.drop_all(vm_name : String, reporter : Jobs::Reporter? = nil, keep : String? = nil) : Nil
        forget(vm_name) unless keep
        names = ours(vm_name) || return
        names.each do |name|
          next if name == keep
          next if Virsh.checkpoint_delete(vm_name, name)
          message = "couldn't delete checkpoint #{name} of #{vm_name} from libvirt"
          reporter ? reporter.log(message) : Log.warn { message }
        end
      end

      def self.invalidate(vm_name : String, why : String, reporter : Jobs::Reporter? = nil) : Nil
        had = !load(vm_name).nil? || !(ours(vm_name) || [] of String).empty?
        drop_all(vm_name, reporter)
        return unless had
        message = "#{why}, so the next backup of #{vm_name} is a full one"
        reporter ? reporter.log(message) : Log.info { message }
      rescue ex
        Log.warn { "couldn't clear the checkpoints of #{vm_name}: #{ex.message}" }
      end

      def self.decide(request : HostTypes::BackupRequest, live : Bool, domain_xml : String, disk : DomainXml::Disk, capacity : Int64, client : S3::Client | Mirrors, reporter : Jobs::Reporter, data_disks : Array(DiskState) = [] of DiskState) : Decision
        vm = request.vm_name
        plan = request.chain
        unless plan && plan.checkpoints
          drop_all(vm, reporter)
          return Decision.new(nil, nil)
        end
        if blocker = blocker(live, domain_xml, disk, data_disks)
          reporter.log("#{blocker}, so taking a full backup and not keeping a checkpoint")
          drop_all(vm, reporter)
          return Decision.new(nil, nil)
        end
        checkpoint = Naming.checkpoint_name(request.object_prefix)
        if parent = plan.parent
          why = parent_problem(vm, parent, disk, capacity, client, data_disks)
          if why.nil?
            reporter.log("taking a changes-only backup, only what changed since the backup at #{parent.object_prefix}")
            return Decision.new(parent, checkpoint)
          end
          reporter.log("taking a full backup instead of a changes-only one: #{why}")
        else
          reporter.log("taking a full backup")
        end
        drop_all(vm, reporter)
        Decision.new(nil, checkpoint)
      end

      def self.blocker(live : Bool, domain_xml : String, disk : DomainXml::Disk, data_disks : Array(DiskState) = [] of DiskState) : String?
        return "the VM is off" unless live
        targets = [disk.target] + data_disks.map(&.target)
        return "the VM has snapshots" if targets.any? { |target| DomainXml.layered?(domain_xml, target) }
        return "the disk isn't qcow2" unless DomainXml.driver_type(domain_xml, disk.target) == "qcow2"
        data_disks.each do |data|
          return "the extra disk #{data.name} isn't qcow2" unless DomainXml.driver_type(domain_xml, data.target) == "qcow2"
        end
        nil
      end

      def self.parent_problem(vm : String, parent : HostTypes::ChainParent, disk : DomainXml::Disk, capacity : Int64, client : S3::Client | Mirrors, data_disks : Array(DiskState) = [] of DiskState) : String?
        pieces = parent.pieces
        return "the panel sent no earlier backups to build on" if pieces.empty?
        return "the chain is already #{pieces.size} backups long" if pieces.size >= MAX_PIECES
        return "the panel's chain doesn't end at the backup it named as the parent" unless pieces.last.object_prefix == parent.object_prefix
        return "the checkpoint name of the earlier backup doesn't match its folder in the bucket" unless parent.checkpoint == Naming.checkpoint_name(parent.object_prefix)
        state = load(vm) || return "this host has no record of the last backup's checkpoint"
        return "the last checkpoint on this host belongs to a different backup" unless state.checkpoint == parent.checkpoint && state.object_prefix == parent.object_prefix
        return "the disk file changed since the last backup" unless state.disk_path == disk.source
        return "the disk size changed since the last backup" unless state.virtual_size == capacity && parent.virtual_size == capacity
        return "an extra disk was added, removed, moved or grown since the last backup" unless same_disks?(state.disks, data_disks)
        names = data_disks.map(&.name).sort
        unless pieces.all? { |piece| piece.disks.map(&.name).sort == names }
          return "the earlier backups don't hold the same extra disks the VM has now"
        end
        unless pieces.all? { |piece| data_disks.all? { |data| piece.disk(data.name).try(&.virtual_size) == data.virtual_size } }
          return "an extra disk's size changed since the last backup"
        end
        return "the panel and this host disagree about the earlier backups" unless same_pieces?(state.pieces, pieces)
        listed = ours(vm) || return "libvirt couldn't list the checkpoints"
        return "libvirt's checkpoints don't match the last backup" unless listed == [parent.checkpoint]
        return "libvirt can't read the change tracking for the last backup" unless Virsh.checkpoint_size(vm, parent.checkpoint)
        unless data_disks.empty?
          bitmaps = Virsh.checkpoint_bitmaps(vm, parent.checkpoint) || return "libvirt couldn't say which disks the last checkpoint tracks"
          wanted = [disk.target] + data_disks.map(&.target)
          return "the last checkpoint doesn't track every disk" unless wanted.all? { |target| bitmaps.includes?(target) }
        end
        missing = pieces.find { |piece| !stored?(client, piece) }
        return "the earlier backup at #{missing.object_prefix} isn't complete in the bucket" if missing
        nil
      rescue ex : S3::Error | Error
        "couldn't check the earlier backups in the bucket: #{ex.message}"
      end

      def self.same_pieces?(left : Array(HostTypes::ChainPiece), right : Array(HostTypes::ChainPiece)) : Bool
        return false unless left.size == right.size
        left.zip(right).all? do |(a, b)|
          a.object_prefix == b.object_prefix && a.sha256 == b.sha256 && a.size_bytes == b.size_bytes && HostTypes::ChainDisk.same?(a.disks, b.disks)
        end
      end

      def self.same_disks?(left : Array(DiskState), right : Array(DiskState)) : Bool
        left.sort_by(&.name) == right.sort_by(&.name)
      end

      def self.stored?(client : S3::Client | Mirrors | Storage, piece : HostTypes::ChainPiece) : Bool
        return false unless Naming.valid_prefix?(piece.object_prefix)
        return false unless client.head(piece.object_prefix + Naming::MANIFEST_OBJECT)
        return false unless client.head(piece.object_prefix + Naming::DISK_OBJECT) == piece.size_bytes
        piece.disks.all? do |data|
          data.name.matches?(DomainXml::DATA_DISK_NAME) && client.head(piece.object_prefix + Naming.data_disk_object(data.name)) == data.size_bytes
        end
      end

      def self.settle(vm : String, checkpoint : String, prefix : String, disk_path : String, piece : HostTypes::ChainPiece, parent : HostTypes::ChainParent?, created_at : Time, reporter : Jobs::Reporter, data_disks : Array(DiskState) = [] of DiskState, destinations : Array(Int64) = [0_i64]) : Nil
        pieces = (parent.try(&.pieces) || [] of HostTypes::ChainPiece) + [piece]
        full_at = parent.try(&.full_at) || created_at.to_unix
        save(State.new(vm, checkpoint, prefix, disk_path, piece.virtual_size, full_at, pieces, data_disks, destinations))
        drop_all(vm, reporter, keep: checkpoint)
      rescue ex
        reporter.log("couldn't save the checkpoint for the next backup (#{ex.message}), so the next one will be a full backup")
        drop_all(vm, reporter)
      end

      def self.agent_plan(vm_name : String, full_every_days : Int32, now : Time, destinations : Array(Int64) = [0_i64]) : HostTypes::ChainPlan
        return HostTypes::ChainPlan.new(false) if full_every_days <= 0
        state = load(vm_name) || return HostTypes::ChainPlan.new(true)
        return HostTypes::ChainPlan.new(true) unless state.destinations == destinations
        return HostTypes::ChainPlan.new(true) if now.to_unix - state.full_at >= full_every_days.to_i64 * 86_400
        return HostTypes::ChainPlan.new(true) if state.pieces.size >= MAX_PIECES
        HostTypes::ChainPlan.new(true, state.parent)
      end
    end
  end
end
