module Hotdish
  module Web
    module Presenters
      module HostTerminal
        record Target, id : Int64, name : String, kind : String, host : Host? do
          def remote? : Bool
            kind == "remote"
          end

          def offered? : Bool
            remote? || Realtime::HostShell.supported?(host)
          end
        end

        def self.lookup(raw : String?) : Target?
          id = raw.try(&.to_i64?)
          return unless id
          row = Hotdish.db.reader.query_one?("SELECT name, kind FROM hosts WHERE id = ?", id, as: {String, String})
          return unless row
          Target.new(id, row[0], row[1], Hotdish::Hosts.get?(id))
        end

        def self.path(id : Int64) : String
          "/hosts/#{id}/terminal"
        end

        def self.socket_path(id : Int64, ticket : String) : String
          "/ws/hosts/#{id}/terminal?ticket=#{URI.encode_www_form(ticket)}"
        end
      end
    end
  end
end
