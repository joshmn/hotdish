require "log"
require "../core"

module Hotdish
  module Backups
    module ChainReset
      Log = ::Log.for("backups.chain")

      def self.mark(vm_id : Int64, reason : String, at : Int64 = Time.utc.to_unix) : Nil
        Hotdish.db.writer.exec(<<-SQL, vm_id, reason, at)
          INSERT INTO backup_chain_resets (vm_id, reason, reset_at) VALUES (?, ?, ?)
          ON CONFLICT (vm_id) DO UPDATE SET reason = excluded.reason, reset_at = excluded.reset_at
          SQL

      rescue ex
        Log.warn { "couldn't record that the next backup of vm #{vm_id} has to be a full one: #{ex.message}" }
      end

      def self.at(vm_id : Int64) : {Int64, String}?
        Hotdish.db.reader.query_one?("SELECT reset_at, reason FROM backup_chain_resets WHERE vm_id = ?", vm_id, as: {Int64, String})
      end
    end
  end
end
