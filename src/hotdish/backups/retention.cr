require "./backups"
require "./chain"
require "./schedule"

module Hotdish
  module Backups
    module Retention
      record Entry, id : Int64, at : Time, size_bytes : Int64 = 0_i64, parent_id : Int64? = nil

      record Policy, keep_daily : Int32, keep_weekly : Int32, keep_monthly : Int32 = 0, max_age_days : Int32? = nil, max_bytes : Int64? = nil do
        def self.for(schedule : Schedule) : Policy
          new(schedule.keep_daily, schedule.keep_weekly, schedule.keep_monthly, schedule.max_age_days, schedule.max_bytes)
        end
      end

      record Plan, doomed : Array(Int64), over_size : Array(Int64), kept_bytes : Int64, stored_bytes : Int64, limit_unmet : Bool do
        def deletions : Array(Int64)
          doomed + over_size
        end
      end

      def self.keep(entries : Array(Entry), keep_daily : Int32, keep_weekly : Int32, location : Time::Location = Time::Location.local, keep_monthly : Int32 = 0) : Set(Int64)
        kept = Set(Int64).new
        newest_first = entries.sort_by { |entry| {-entry.at.to_unix, -entry.id} }
        return kept if newest_first.empty?
        kept << newest_first.first.id
        pick(newest_first, keep_daily, kept) { |at| at.in(location).to_s("%Y-%m-%d") }
        pick(newest_first, keep_weekly, kept) do |at|
          year, week = at.in(location).calendar_week
          "#{year}-#{week}"
        end
        pick(newest_first, keep_monthly, kept) { |at| at.in(location).to_s("%Y-%m") }
        kept
      end

      def self.buckets(entries : Array(Entry), keep_daily : Int32, keep_weekly : Int32, location : Time::Location = Time::Location.local, keep_monthly : Int32 = 0) : Hash(Int64, Array(String))
        found = Hash(Int64, Array(String)).new
        newest_first = entries.sort_by { |entry| {-entry.at.to_unix, -entry.id} }
        return found if newest_first.empty?
        (found[newest_first.first.id] ||= [] of String) << "newest"
        chosen(newest_first, keep_daily) { |moment| moment.in(location).to_s("%Y-%m-%d") }.each { |id| (found[id] ||= [] of String) << "daily" }
        chosen(newest_first, keep_weekly) do |moment|
          year, week = moment.in(location).calendar_week
          "#{year}-#{week}"
        end.each { |id| (found[id] ||= [] of String) << "weekly" }
        chosen(newest_first, keep_monthly) { |moment| moment.in(location).to_s("%Y-%m") }.each { |id| (found[id] ||= [] of String) << "monthly" }
        found
      end

      def self.prune(entries : Array(Entry), keep_daily : Int32, keep_weekly : Int32, location : Time::Location = Time::Location.local) : Array(Int64)
        kept = keep(entries, keep_daily, keep_weekly, location)
        entries.reject { |entry| kept.includes?(entry.id) }.sort_by(&.at).map(&.id)
      end

      def self.prune_with_chains(entries : Array(Entry), kept : Set(Int64), parents : Hash(Int64, Int64?)) : Array(Int64)
        needed = Chain.keep_with_ancestors(kept, parents)
        entries.reject { |entry| needed.includes?(entry.id) }.sort_by { |entry| {-entry.at.to_unix, -entry.id} }.map(&.id)
      end

      def self.plan(entries : Array(Entry), policy : Policy, now : Time, pinned : Enumerable(Int64) = [] of Int64, location : Time::Location = Time::Location.local) : Plan
        stored = entries.sum(0_i64, &.size_bytes)
        return Plan.new([] of Int64, [] of Int64, 0_i64, 0_i64, false) if entries.empty?
        newest = entries.max_by { |entry| {entry.at.to_unix, entry.id} }.id
        kept = keep(entries, policy.keep_daily, policy.keep_weekly, location, policy.keep_monthly)
        if days = policy.max_age_days
          cutoff = now - days.days
          old = entries.select { |entry| entry.id != newest && entry.at < cutoff }.map(&.id).to_set
          kept.subtract(old)
        end
        held = pinned.to_set
        parents = entries.to_h { |entry| {entry.id, entry.parent_id} }
        needed = Chain.keep_with_ancestors(kept | held, parents)
        doomed = entries.reject { |entry| needed.includes?(entry.id) }.sort_by { |entry| {-entry.at.to_unix, -entry.id} }.map(&.id)
        remaining = entries.select { |entry| needed.includes?(entry.id) }
        kept_bytes = remaining.sum(0_i64, &.size_bytes)
        over_size = [] of Int64
        limit = policy.max_bytes
        if limit
          while kept_bytes > limit
            depended_on = remaining.compact_map(&.parent_id).to_set | held
            candidate = remaining.reject { |entry| entry.id == newest || depended_on.includes?(entry.id) }.min_by? { |entry| {entry.at.to_unix, entry.id} }
            break unless candidate
            remaining.delete(candidate)
            kept_bytes -= candidate.size_bytes
            over_size << candidate.id
          end
        end
        Plan.new(doomed, over_size, kept_bytes, stored, !limit.nil? && kept_bytes > limit)
      end

      private def self.chosen(newest_first : Array(Entry), count : Int32, & : Time -> String) : Array(Int64)
        ids = [] of Int64
        return ids if count <= 0
        seen = Set(String).new
        newest_first.each do |entry|
          bucket = yield entry.at
          next if seen.includes?(bucket)
          break if seen.size >= count
          seen << bucket
          ids << entry.id
        end
        ids
      end

      private def self.pick(newest_first : Array(Entry), count : Int32, kept : Set(Int64), & : Time -> String) : Nil
        return if count <= 0
        seen = Set(String).new
        newest_first.each do |entry|
          bucket = yield entry.at
          next if seen.includes?(bucket)
          break if seen.size >= count
          seen << bucket
          kept << entry.id
        end
      end
    end
  end
end
