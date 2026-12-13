require "json"
require "../vms/vm"
require "./errors"
require "./rules"

module Hotdish
  module Firewalls
    record Firewall, id : Int64, name : String, created_at : Int64, updated_at : Int64 do
      include JSON::Serializable

      def self.from_rs(rs : DB::ResultSet) : Firewall
        new(rs.read(Int64), rs.read(String), rs.read(Int64), rs.read(Int64))
      end
    end

    record State, applied : String?, error : String?, updated_at : Int64

    module Repo
      COLUMNS      = "id, name, created_at, updated_at"
      RULE_COLUMNS = "protocol, port_from, port_to, source, note"

      def self.all : Array(Firewall)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM firewalls ORDER BY name COLLATE NOCASE, id") { |rs| Firewall.from_rs(rs) }
      end

      def self.find?(id : Int64) : Firewall?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM firewalls WHERE id = ?", id) { |rs| Firewall.from_rs(rs) }
      end

      def self.find!(id : Int64) : Firewall
        find?(id) || raise NotFoundError.new("that firewall doesn't exist")
      end

      def self.find_by_name?(name : String) : Firewall?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM firewalls WHERE name = ?", name) { |rs| Firewall.from_rs(rs) }
      end

      def self.rules(firewall_id : Int64) : Array(Rule)
        Hotdish.db.reader.query_all("SELECT #{RULE_COLUMNS} FROM firewall_rules WHERE firewall_id = ? ORDER BY position, id", firewall_id) { |rs| Rule.from_rs(rs) }
      end

      def self.insert(conn : DB::Connection, name : String) : Int64
        conn.exec("INSERT INTO firewalls (name) VALUES (?)", name).last_insert_id
      end

      def self.replace_rules(conn : DB::Connection, firewall_id : Int64, rules : Array(Rule)) : Nil
        conn.exec("DELETE FROM firewall_rules WHERE firewall_id = ?", firewall_id)
        rules.each_with_index do |rule, index|
          conn.exec(<<-SQL, firewall_id, index, rule.protocol, rule.port_from, rule.port_to, rule.source, rule.note)
            INSERT INTO firewall_rules (firewall_id, position, protocol, port_from, port_to, source, note) VALUES (?, ?, ?, ?, ?, ?, ?)
            SQL
        end
      end

      def self.for_vm(vm_id : Int64) : Array(Firewall)
        Hotdish.db.reader.query_all(<<-SQL, vm_id) { |rs| Firewall.from_rs(rs) }
          SELECT f.id, f.name, f.created_at, f.updated_at
          FROM vm_firewalls vf JOIN firewalls f ON f.id = vf.firewall_id
          WHERE vf.vm_id = ?
          ORDER BY f.name COLLATE NOCASE, f.id
          SQL
      end

      def self.vm_ids(firewall_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT vm_id FROM vm_firewalls WHERE firewall_id = ? ORDER BY vm_id", firewall_id, as: Int64)
      end

      def self.vms(firewall_id : Int64) : Array(VMs::VM)
        vm_ids(firewall_id).compact_map { |id| VMs::Repo.find?(id) }.sort_by!(&.name)
      end

      def self.assign(conn : DB::Connection, vm_id : Int64, firewall_ids : Array(Int64)) : Nil
        conn.exec("DELETE FROM vm_firewalls WHERE vm_id = ?", vm_id)
        firewall_ids.uniq.each { |id| conn.exec("INSERT INTO vm_firewalls (vm_id, firewall_id) VALUES (?, ?)", vm_id, id) }
      end

      def self.rules_for(firewall_ids : Array(Int64)) : Array(Rule)?
        return if firewall_ids.empty?
        firewall_ids.uniq.flat_map { |id| rules(id) }
      end

      def self.desired(vm_id : Int64) : Array(HostTypes::FirewallRule)?
        rules_for(for_vm(vm_id).map(&.id)).try(&.map(&.to_host).uniq!)
      end

      def self.state(vm_id : Int64) : State?
        Hotdish.db.reader.query_one?("SELECT applied, error, updated_at FROM vm_firewall_state WHERE vm_id = ?", vm_id) do |rs|
          State.new(rs.read(String?), rs.read(String?), rs.read(Int64))
        end
      end

      def self.record_applied(vm_id : Int64, rules : Array(HostTypes::FirewallRule)?) : Nil
        record_applied(Hotdish.db.writer, vm_id, rules)
      end

      def self.record_applied(conn : DB::Database | DB::Connection, vm_id : Int64, rules : Array(HostTypes::FirewallRule)?) : Nil
        conn.exec(<<-SQL, vm_id, rules.try(&.to_json))
          INSERT INTO vm_firewall_state (vm_id, applied, error, updated_at) VALUES (?, ?, NULL, unixepoch())
          ON CONFLICT (vm_id) DO UPDATE SET applied = excluded.applied, error = NULL, updated_at = excluded.updated_at
          SQL
      end

      def self.clear_state(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM vm_firewall_state WHERE vm_id = ?", vm_id)
      end

      def self.record_error(vm_id : Int64, message : String) : Nil
        Hotdish.db.writer.exec(<<-SQL, vm_id, message)
          INSERT INTO vm_firewall_state (vm_id, applied, error, updated_at) VALUES (?, NULL, ?, unixepoch())
          ON CONFLICT (vm_id) DO UPDATE SET error = excluded.error, updated_at = excluded.updated_at
          SQL
      end
    end
  end
end
