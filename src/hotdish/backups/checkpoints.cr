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

      record State,
        vm_name : String,
        checkpoint : String,
        object_prefix : String,
        disk_path : String,
        virtual_size : Int64,
        full_at : Int64,
        pieces : Array(HostTypes::ChainPiece) do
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

      def self.decide(request : HostTypes::BackupRequest, live : Bool, domain_xml : String, disk : DomainXml::Disk, capacity : Int64, client : S3::Client, reporter : Jobs::Reporter, data_disks : Array(DomainXml::DataDisk) = [] of DomainXml::DataDisk) : Decision
        vm = request.vm_name
        plan = request.chain
        unless plan && plan.checkpoints
          drop_all(vm, reporter)
          return Decision.new(nil, nil)
        end
        if blocker = blocker(live, domain_xml, disk) || (data_disks.empty? ? nil : "the vm has extra disks")
          reporter.log("#{blocker}, so taking a full backup and not keeping a checkpoint")
          drop_all(vm, reporter)
          return Decision.new(nil, nil)
        end
        checkpoint = Naming.checkpoint_name(request.object_prefix)
        if parent = plan.parent
          why = parent_problem(vm, parent, disk, capacity, client)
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

      def self.blocker(live : Bool, domain_xml : String, disk : DomainXml::Disk) : String?
        return "the VM is off" unless live
        return "the VM has snapshots" if DomainXml.layered?(domain_xml, disk.target)
        type = DomainXml.driver_type(domain_xml, disk.target)
        return "the disk isn't qcow2" unless type == "qcow2"
        nil
      end

      def self.parent_problem(vm : String, parent : HostTypes::ChainParent, disk : DomainXml::Disk, capacity : Int64, client : S3::Client) : String?
        pieces = parent.pieces
        return "the panel sent no earlier backups to build on" if pieces.empty?
        return "the chain is already #{pieces.size} backups long" if pieces.size >= MAX_PIECES
        return "the panel's chain doesn't end at the backup it named as the parent" unless pieces.last.object_prefix == parent.object_prefix
        return "the checkpoint name of the earlier backup doesn't match its folder in the bucket" unless parent.checkpoint == Naming.checkpoint_name(parent.object_prefix)
        state = load(vm) || return "this host has no record of the last backup's checkpoint"
        return "the last checkpoint on this host belongs to a different backup" unless state.checkpoint == parent.checkpoint && state.object_prefix == parent.object_prefix
        return "the disk file changed since the last backup" unless state.disk_path == disk.source
        return "the disk size changed since the last backup" unless state.virtual_size == capacity && parent.virtual_size == capacity
        return "the panel and this host disagree about the earlier backups" unless same_pieces?(state.pieces, pieces)
        listed = ours(vm) || return "libvirt couldn't list the checkpoints"
        return "libvirt's checkpoints don't match the last backup" unless listed == [parent.checkpoint]
        return "libvirt can't read the change tracking for the last backup" unless Virsh.checkpoint_size(vm, parent.checkpoint)
        missing = pieces.find { |piece| !stored?(client, piece) }
        return "the earlier backup at #{missing.object_prefix} isn't complete in the bucket" if missing
        nil
      rescue ex : S3::Error
        "couldn't check the earlier backups in the bucket: #{ex.message}"
      end

      def self.same_pieces?(left : Array(HostTypes::ChainPiece), right : Array(HostTypes::ChainPiece)) : Bool
        return false unless left.size == right.size
        left.zip(right).all? { |(a, b)| a.object_prefix == b.object_prefix && a.sha256 == b.sha256 && a.size_bytes == b.size_bytes }
      end

      def self.stored?(client : S3::Client, piece : HostTypes::ChainPiece) : Bool
        return false unless Naming.valid_prefix?(piece.object_prefix)
        return false unless client.head(piece.object_prefix + Naming::MANIFEST_OBJECT)
        client.head(piece.object_prefix + Naming::DISK_OBJECT) == piece.size_bytes
      end

      def self.settle(vm : String, checkpoint : String, prefix : String, disk_path : String, piece : HostTypes::ChainPiece, parent : HostTypes::ChainParent?, created_at : Time, reporter : Jobs::Reporter) : Nil
        pieces = (parent.try(&.pieces) || [] of HostTypes::ChainPiece) + [piece]
        full_at = parent.try(&.full_at) || created_at.to_unix
        save(State.new(vm, checkpoint, prefix, disk_path, piece.virtual_size, full_at, pieces))
        drop_all(vm, reporter, keep: checkpoint)
      rescue ex
        reporter.log("couldn't save the checkpoint for the next backup (#{ex.message}), so the next one will be a full backup")
        drop_all(vm, reporter)
      end

      def self.agent_plan(vm_name : String, full_every_days : Int32, now : Time) : HostTypes::ChainPlan
        return HostTypes::ChainPlan.new(false) if full_every_days <= 0
        state = load(vm_name) || return HostTypes::ChainPlan.new(true)
        return HostTypes::ChainPlan.new(true) if now.to_unix - state.full_at >= full_every_days.to_i64 * 86_400
        return HostTypes::ChainPlan.new(true) if state.pieces.size >= MAX_PIECES
        HostTypes::ChainPlan.new(true, state.parent)
      end
    end
  end
end
