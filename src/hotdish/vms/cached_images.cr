require "json"
require "../host"
require "../hosts"
require "./images"
require "./host_images"

module Hotdish
  module VMs
    module CachedImages
      def self.all : Hash(Int64, Array(String))
        rows = Hotdish.db.reader.query_all("SELECT id, cached_os FROM hosts WHERE cached_os IS NOT NULL", as: {Int64, String})
        rows.each_with_object({} of Int64 => Array(String)) do |(id, raw), cached|
          parsed = parse(raw)
          cached[id] = parsed if parsed
        end
      end

      def self.for_host(host_id : Int64) : Array(String)?
        raw = Hotdish.db.reader.query_one?("SELECT cached_os FROM hosts WHERE id = ?", host_id, as: String?)
        raw ? parse(raw) : nil
      end

      def self.store(host_id : Int64, os_ids : Array(String)) : Nil
        Hotdish.db.writer.exec("UPDATE hosts SET cached_os = ?, cached_os_at = unixepoch() WHERE id = ?", os_ids.uniq.sort.to_json, host_id)
      end

      def self.refresh(host : Host) : Array(String)?
        listing = HostImages.listing(host)
        return if listing.error
        os_ids = listing.rows.select { |row| row.state == "downloaded" }.compact_map(&.os_id)
        store(host.id, os_ids)
        os_ids
      end

      def self.note(host_id : Int64, image : Image) : Nil
        current = for_host(host_id) || [] of String
        os_id = Images.os_id_for(image)
        return if current.includes?(os_id)
        store(host_id, current + [os_id])
      rescue error
        Log.warn { "couldn't note #{image.name} as cached on host #{host_id}: #{error.message}" }
      end

      def self.note_image_id(host_id : Int64, image_id : Int64?) : Nil
        image_id.try { |id| Images.find?(id).try { |image| note(host_id, image) } }
      end

      private def self.parse(raw : String) : Array(String)?
        Array(String).from_json(raw)
      rescue JSON::ParseException
        nil
      end
    end
  end
end
