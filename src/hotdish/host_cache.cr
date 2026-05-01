require "json"
require "./hosts"

module Hotdish
  module HostCache
    def self.smart(host_id : Int64) : {Array(HostTypes::SmartReport), Int64}?
      row = Hotdish.db.reader.query_one?("SELECT smart_report, smart_checked_at FROM hosts WHERE id = ?", host_id, as: {String?, Int64?})
      return nil unless row
      raw, at = row
      return nil unless raw && at
      {Array(HostTypes::SmartReport).from_json(raw), at}
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    def self.store_smart(host_id : Int64, reports : Array(HostTypes::SmartReport)) : Nil
      Hotdish.db.writer.exec("UPDATE hosts SET smart_report = ?, smart_checked_at = unixepoch() WHERE id = ?", reports.to_json, host_id)
    end

    def self.refresh_smart(host_id : Int64, live : Host) : Array(HostTypes::SmartReport)
      reports = live.smart
      store_smart(host_id, reports)
      reports
    end

    def self.updates(host_id : Int64) : {HostTypes::PendingUpdates, Int64}?
      row = Hotdish.db.reader.query_one?("SELECT pending_updates, updates_checked_at FROM hosts WHERE id = ?", host_id, as: {String?, Int64?})
      return nil unless row
      raw, at = row
      return nil unless raw && at
      {HostTypes::PendingUpdates.from_json(raw), at}
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    def self.store_updates(host_id : Int64, updates : HostTypes::PendingUpdates) : Nil
      Hotdish.db.writer.exec("UPDATE hosts SET pending_updates = ?, updates_checked_at = unixepoch() WHERE id = ?", updates.to_json, host_id)
    end

    def self.refresh_updates(host_id : Int64, live : Host) : HostTypes::PendingUpdates
      updates = live.pending_updates
      store_updates(host_id, updates)
      updates
    end

    def self.tailscale_ssh(host_id : Int64) : String?
      Hotdish.db.reader.query_one?("SELECT tailscale_ssh_state FROM hosts WHERE id = ?", host_id, as: String?)
    end

    def self.store_tailscale_ssh(host_id : Int64, state : String) : Nil
      Hotdish.db.writer.exec("UPDATE hosts SET tailscale_ssh_state = ? WHERE id = ?", state, host_id)
    end

    def self.refresh_tailscale_ssh(host_id : Int64, live : Host) : String
      state = live.tailscale_ssh
      store_tailscale_ssh(host_id, state)
      state
    end

    def self.clear(host_id : Int64) : Nil
      Hotdish.db.writer.exec("UPDATE hosts SET smart_report = NULL, smart_checked_at = NULL, pending_updates = NULL, updates_checked_at = NULL, tailscale_ssh_state = NULL WHERE id = ?", host_id)
    end
  end
end
