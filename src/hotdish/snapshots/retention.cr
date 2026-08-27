require "./schedule"

module Hotdish
  module Snapshots
    module Retention
      record Item, name : String, created_at : Int64, bytes : Int64, automatic : Bool

      record Deletion, item : Item, reason : String

      record Plan, deletions : Array(Deletion), total_bytes : Int64, limit_bytes : Int64?, left : Array(Item) do
        def over? : Bool
          limit = limit_bytes
          !limit.nil? && total_bytes > limit
        end

        def manual_blocking? : Bool
          over? && !(left.first?.try(&.automatic) || false)
        end

        def manual_bytes : Int64
          left.reject(&.automatic).sum(0_i64, &.bytes)
        end
      end

      def self.plan(items : Array(Item), keep : Int32, max_age : Time::Span?, limit_bytes : Int64?, now : Int64) : Plan
        left = items.sort_by { |item| {item.created_at, item.name} }
        deletions = [] of Deletion
        autos_newest_first = left.select(&.automatic).reverse
        autos_newest_first.each_with_index do |item, index|
          next if index < keep
          deletions << Deletion.new(item, "keep")
        end
        if age = max_age
          cutoff = now - age.total_seconds.to_i64
          left.each do |item|
            next unless item.automatic && item.created_at < cutoff
            next if deletions.any? { |deletion| deletion.item.name == item.name }
            deletions << Deletion.new(item, "age")
          end
        end
        deletions.each { |deletion| left = remove(left, deletion.item.name) }
        if limit = limit_bytes
          while total(left) > limit && (first = left.first?) && first.automatic
            deletions << Deletion.new(first, "space")
            left = remove(left, first.name)
          end
        end
        ordered = deletions.sort_by { |deletion| {deletion.item.created_at, deletion.item.name} }
        Plan.new(ordered, total(left), limit_bytes, left)
      end

      def self.room(items : Array(Item), limit : Int32) : Item?
        return if items.size < limit
        items.select(&.automatic).min_by? { |item| {item.created_at, item.name} }
      end

      def self.total(items : Array(Item)) : Int64
        items.sum(0_i64, &.bytes)
      end

      private def self.remove(items : Array(Item), name : String) : Array(Item)
        index = items.index { |item| item.name == name } || return items
        result = items.dup
        removed = result.delete_at(index)
        if index > 0
          below = result[index - 1]
          result[index - 1] = below.copy_with(bytes: below.bytes + removed.bytes)
        end
        result
      end
    end
  end
end
