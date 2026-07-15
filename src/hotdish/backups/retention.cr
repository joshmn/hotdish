require "./backups"
require "./chain"

module Hotdish
  module Backups
    module Retention
      record Entry, id : Int64, at : Time

      def self.keep(entries : Array(Entry), keep_daily : Int32, keep_weekly : Int32, location : Time::Location = Time::Location.local) : Set(Int64)
        kept = Set(Int64).new
        newest_first = entries.sort_by { |entry| {-entry.at.to_unix, -entry.id} }
        return kept if newest_first.empty?
        kept << newest_first.first.id
        pick(newest_first, keep_daily, kept) { |at| at.in(location).to_s("%Y-%m-%d") }
        pick(newest_first, keep_weekly, kept) do |at|
          year, week = at.in(location).calendar_week
          "#{year}-#{week}"
        end
        kept
      end

      def self.prune(entries : Array(Entry), keep_daily : Int32, keep_weekly : Int32, location : Time::Location = Time::Location.local) : Array(Int64)
        kept = keep(entries, keep_daily, keep_weekly, location)
        entries.reject { |entry| kept.includes?(entry.id) }.sort_by(&.at).map(&.id)
      end

      def self.prune_with_chains(entries : Array(Entry), kept : Set(Int64), parents : Hash(Int64, Int64?)) : Array(Int64)
        needed = Chain.keep_with_ancestors(kept, parents)
        entries.reject { |entry| needed.includes?(entry.id) }.sort_by { |entry| {-entry.at.to_unix, -entry.id} }.map(&.id)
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
