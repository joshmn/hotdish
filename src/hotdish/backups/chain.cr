require "json"
require "./backups"
require "./backup"
require "./manifest"
require "./naming"
require "./schedule"
require "./chain_reset"

module Hotdish
  module Backups
    module Chain
      Log = ::Log.for("backups.chain")

      MAX_PIECES = 60

      def self.reset(vm_id : Int64, reason : String, at : Int64 = Time.utc.to_unix) : Nil
        ChainReset.mark(vm_id, reason, at)
      end

      def self.reset_at(vm_id : Int64) : {Int64, String}?
        ChainReset.at(vm_id)
      end

      def self.plan(vm : VMs::VM, host : Host, schedule : Schedule, now : Time = Time.utc) : HostTypes::ChainPlan?
        return nil unless host.backup_chains?
        days = schedule.full_every
        return HostTypes::ChainPlan.new(false) if days <= 0
        HostTypes::ChainPlan.new(true, parent_for(vm, days, now))
      end

      def self.parent_for(vm : VMs::VM, days : Int32, now : Time) : HostTypes::ChainParent?
        latest = Store.latest_success(vm.id) || return nil
        return nil unless latest.host_id == vm.host_id
        return nil unless Copies.ids(latest.id, "succeeded") == Destinations.selected(vm.id)
        checkpoint = latest.checkpoint || return nil
        return nil unless checkpoint == Naming.checkpoint_name(latest.object_prefix)
        if reset = reset_at(vm.id)
          return nil if reset[0] >= latest.started_at
        end
        members = Store.chain_of(latest) || return nil
        return nil if members.any? { |member| Store.deleting?(member.id) }
        return nil if members.size >= MAX_PIECES
        full = members.first
        return nil if now.to_unix - full.started_at >= days.to_i64 * 86_400
        pieces = members.map { |member| piece(member) }
        HostTypes::ChainParent.new(latest.object_prefix, checkpoint, pieces.last.virtual_size, full.started_at, pieces)
      rescue ex : Error
        Log.warn { "the next backup of #{vm.name} will be a full one: #{ex.message}" }
        nil
      end

      def self.piece(backup : Backup) : HostTypes::ChainPiece
        sha256 = backup.sha256 || raise Error.new("backup #{backup.id} has no recorded checksum, so it can't be restored")
        size = backup.size_bytes || raise Error.new("backup #{backup.id} has no recorded size, so it can't be restored")
        text = backup.manifest || raise Error.new("backup #{backup.id} has no recorded manifest, so it can't be restored")
        parsed = begin
          JSON.parse(text)
        rescue JSON::ParseException
          raise Error.new("backup #{backup.id} has an unreadable manifest, so it can't be restored")
        end
        virtual_size = parsed["source_disk_virtual_size"]?.try(&.as_i64?)
        source_bytes = parsed["source_disk_bytes"]?.try(&.as_i64?)
        raise Error.new("backup #{backup.id} has no recorded disk size, so it can't be restored") unless virtual_size && source_bytes
        HostTypes::ChainPiece.new(backup.object_prefix, sha256, size, virtual_size, source_bytes, chain_disks(backup, parsed))
      end

      def self.chain_disks(backup : Backup, parsed : JSON::Any) : Array(HostTypes::ChainDisk)
        list = parsed["disks"]?.try(&.as_a?) || return [] of HostTypes::ChainDisk
        list.map do |item|
          entry = Manifest::DiskEntry.from_json(item.to_json)
          HostTypes::ChainDisk.new(entry.name, entry.sha256, entry.size_bytes, entry.virtual_size, entry.source_bytes)
        end
      rescue JSON::SerializableError | JSON::ParseException
        raise Error.new("backup #{backup.id} lists its extra disks in a way Hot Dish can't read, so it can't be used")
      end

      def self.earlier_pieces(backup : Backup) : Array(HostTypes::ChainPiece)
        return [] of HostTypes::ChainPiece if backup.full?
        members = Store.chain_of(backup) || raise Error.new("backup #{backup.id} builds on an earlier backup that's gone, so it can't be restored")
        members[0...-1].map { |member| piece(member) }
      end

      def self.restorable?(backup : Backup) : Bool
        return false unless backup.restorable?
        backup.full? || !Store.chain_of(backup).nil?
      end

      def self.depends_on(backup : Backup) : Array(Backup)
        return [] of Backup if backup.full?
        (Store.chain_of(backup) || [] of Backup)[0...-1]
      end

      def self.keep_with_ancestors(kept : Set(Int64), parents : Hash(Int64, Int64?)) : Set(Int64)
        closure = Set(Int64).new
        kept.each do |id|
          current = id.as(Int64?)
          steps = 0
          while current && steps <= MAX_PIECES * 2
            break unless closure.add?(current)
            current = parents[current]?
            steps += 1
          end
        end
        closure
      end
    end
  end
end
