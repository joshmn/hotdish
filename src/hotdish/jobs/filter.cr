module Hotdish
  module Jobs
    class FilterError < Exception
    end

    record Filter, statuses : Array(String)? = nil, kinds : Array(String)? = nil, except_kinds : Array(String)? = nil, host_id : Int64? = nil do
      record Group, key : String, label : String, kinds : Array(String)

      STATUSES = {
        "running"   => ["queued", "running"],
        "waiting"   => ["waiting"],
        "failed"    => ["failed"],
        "succeeded" => ["succeeded"],
        "cancelled" => ["cancelled"],
        "queued"    => ["queued"],
      }

      STATUS_CHOICES = [{"all", "All"}, {"running", "Running"}, {"waiting", "Waiting"}, {"failed", "Failed"}, {"succeeded", "Succeeded"}]

      OTHER = "other"

      GROUPS = [
        Group.new("backups", "Backups", ["backup", "db_backup", "backup_delete"]),
        Group.new("restores", "Restores", ["restore", "drill"]),
        Group.new("moves", "Moves", ["vm.move"]),
        Group.new("snapshots", "Snapshots", ["snapshot.create", "snapshot.delete", "snapshot.revert"]),
        Group.new("installs", "Installs and updates", ["vm.create", "vm.reinstall", "host.install", "host.join", "host.upgrade", "host.agent_upgrade"]),
        Group.new("images", "Images and ISOs", ["image.refresh", "image.download", "iso.download"]),
      ]

      def self.kind_choices : Array({String, String})
        [{"all", "All"}] + GROUPS.map { |group| {group.key, group.label} } + [{OTHER, "Other"}]
      end

      def self.group_for(kind : String) : String
        GROUPS.find { |group| group.kinds.includes?(kind) }.try(&.key) || OTHER
      end

      def self.statuses_for(key : String?) : Array(String)?
        value = key.to_s.strip.downcase
        return nil if value.empty? || value == "all"
        STATUSES[value]? || raise FilterError.new("status must be one of all, #{STATUSES.keys.join(", ")}")
      end

      def self.build(status : String?, kind : String?, host_id : Int64?) : Filter
        group = kind.to_s.strip.downcase
        kinds = nil
        except = nil
        unless group.empty? || group == "all"
          if group == OTHER
            except = GROUPS.flat_map(&.kinds)
          else
            found = GROUPS.find { |entry| entry.key == group } || raise FilterError.new("kind must be one of all, #{GROUPS.map(&.key).join(", ")}, #{OTHER}")
            kinds = found.kinds
          end
        end
        new(statuses_for(status), kinds, except, host_id)
      end

      def where : {String, Array(DB::Any)}
        clauses = [] of String
        args = [] of DB::Any
        add_in(clauses, args, "status", statuses, false)
        add_in(clauses, args, "kind", kinds, false)
        add_in(clauses, args, "kind", except_kinds, true)
        if host = host_id
          clauses << "(host_id = ? OR id IN (SELECT job_id FROM job_slots WHERE host_id = ?))"
          args << host
          args << host
        end
        {clauses.join(" AND "), args}
      end

      private def add_in(clauses : Array(String), args : Array(DB::Any), column : String, values : Array(String)?, negate : Bool) : Nil
        return unless values
        clauses << "#{column} #{negate ? "NOT IN" : "IN"} (#{values.map { "?" }.join(", ")})"
        values.each { |value| args << value }
      end
    end
  end
end
