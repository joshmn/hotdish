require "uri"
require "../../jobs/runner"

module Hotdish
  module Web
    module Presenters
      module JobSubjects
        alias Resolver = Proc(Array(Int64), Hash(Int64, String))

        @@resolvers = {} of String => Resolver

        def self.register(type : String, &block : Array(Int64) -> Hash(Int64, String)) : Nil
          @@resolvers[type] = block
        end

        def self.resolvable?(type : String) : Bool
          @@resolvers.has_key?(type)
        end

        def self.paths(subjects : Enumerable(Hotdish::Jobs::Subject)) : Hash({String, Int64}, String)
          found = {} of {String, Int64} => String
          subjects.select(&.id).group_by(&.type).each do |type, group|
            resolver = @@resolvers[type]? || next
            ids = group.compact_map(&.id).uniq
            resolver.call(ids).each { |id, path| found[{type, id}] = path }
          end
          found
        end

        def self.paths_for(jobs : Enumerable(Hotdish::Jobs::Job)) : Hash({String, Int64}, String)
          paths(jobs.map(&.subject))
        end

        def self.path(subject : Hotdish::Jobs::Subject) : String?
          id = subject.id || return nil
          paths([subject])[{subject.type, id}]?
        end

        def self.lookup(subject : Hotdish::Jobs::Subject, known : Hash({String, Int64}, String)) : String?
          id = subject.id || return nil
          known[{subject.type, id}]?
        end

        def self.type_label(type : String) : String
          case type
          when Hotdish::Jobs::Subject::VM              then "VM"
          when Hotdish::Jobs::Subject::HOST            then "Host"
          when Hotdish::Jobs::Subject::BACKUP          then "Backup"
          when Hotdish::Jobs::Subject::PRIVATE_NETWORK then "Private network"
          when Hotdish::Jobs::Subject::FIREWALL        then "Firewall"
          when Hotdish::Jobs::Subject::IMAGE           then "Image"
          when Hotdish::Jobs::Subject::HOST_INSTALL    then "Host install"
          when Hotdish::Jobs::Subject::ISO             then "ISO"
          else                                              type.tr("_", " ").capitalize
          end
        end

        private def self.placeholders(ids : Array(Int64)) : String
          Array.new(ids.size, "?").join(", ")
        end

        private def self.rows(sql : String, ids : Array(Int64), & : DB::ResultSet -> {Int64, String}?) : Hash(Int64, String)
          found = {} of Int64 => String
          args = ids.map(&.as(DB::Any))
          Hotdish.db.reader.query_each(sql.sub("%s", placeholders(ids)), args: args) do |rs|
            (yield rs).try { |pair| found[pair[0]] = pair[1] }
          end
          found
        end

        register(Hotdish::Jobs::Subject::VM) do |ids|
          rows("SELECT id, name FROM vms WHERE id IN (%s)", ids) do |rs|
            {rs.read(Int64), "/vms/#{URI.encode_path_segment(rs.read(String))}"}
          end
        end

        register(Hotdish::Jobs::Subject::HOST) do |ids|
          rows("SELECT id FROM hosts WHERE id IN (%s)", ids) do |rs|
            id = rs.read(Int64)
            {id, "/hosts/#{id}"}
          end
        end

        register(Hotdish::Jobs::Subject::BACKUP) do |ids|
          rows("SELECT b.id, b.kind, v.name FROM backups b LEFT JOIN vms v ON v.id = b.vm_id WHERE b.id IN (%s)", ids) do |rs|
            id = rs.read(Int64)
            kind = rs.read(String)
            vm_name = rs.read(String?)
            if kind == "database"
              {id, "/backups"}
            elsif vm_name
              {id, "/vms/#{URI.encode_path_segment(vm_name)}/protect"}
            end
          end
        end

        register(Hotdish::Jobs::Subject::PRIVATE_NETWORK) do |ids|
          rows("SELECT id FROM private_networks WHERE id IN (%s)", ids) do |rs|
            id = rs.read(Int64)
            {id, "/network/private/#{id}"}
          end
        end

        register(Hotdish::Jobs::Subject::FIREWALL) do |ids|
          rows("SELECT id FROM firewalls WHERE id IN (%s)", ids) do |rs|
            id = rs.read(Int64)
            {id, "/network/firewalls/#{id}"}
          end
        end

        register(Hotdish::Jobs::Subject::ISO) do |ids|
          rows("SELECT id, host_id FROM isos WHERE id IN (%s)", ids) do |rs|
            id = rs.read(Int64)
            {id, "/hosts/#{rs.read(Int64)}/isos"}
          end
        end

        register(Hotdish::Jobs::Subject::IMAGE) do |ids|
          rows("SELECT id FROM images WHERE id IN (%s)", ids) do |rs|
            {rs.read(Int64), "/system/images"}
          end
        end

        register(Hotdish::Jobs::Subject::HOST_INSTALL) do |ids|
          rows("SELECT id FROM host_installs WHERE id IN (%s)", ids) do |rs|
            {rs.read(Int64), "/hosts"}
          end
        end
      end
    end
  end
end
