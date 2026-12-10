module Hotdish
  module Web
    module Presenters
      module HostInventory
        record Row,
          id : Int64,
          name : String,
          kind : String,
          status : String,
          agent_version : String?,
          arch : String?,
          last_seen_at : Int64?,
          behind_events : Int64,
          vm_count : Int64,
          connected : Bool,
          flagged_outdated : Bool,
          s3_custom : Bool,
          s3_prefix : String,
          cert_not_after : Int64? = nil,
          address : String? = nil,
          connected_from : String? = nil,
          needs_hardening : Bool = false,
          tailscale : Bool? = nil,
          choices_blocked : Bool = false,
          accepts_new_vms : Bool = true,
          return_memory : Bool = true,
          cpu_mode : String? = nil,
          cpu_model : String? = nil,
          os_name : String? = nil,
          kernel_running : String? = nil,
          kernel_installed : String? = nil,
          agent_build : String? = nil do
          def local? : Bool
            kind == "local"
          end

          def too_old? : Bool
            version = agent_version
            !local? && (flagged_outdated || (!version.nil? && !Remote.version_at_least?(version)))
          end

          def behind_panel? : Bool
            !local? && Remote.behind_panel?(agent_version)
          end

          def outdated? : Bool
            too_old? || behind_panel?
          end

          def different_build? : Bool
            !local? && Remote.different_build?(agent_version, agent_build)
          end

          def version_text : String
            return Hotdish.version_text if local?
            version = agent_version || return "-"
            Hotdish.version_text(version, agent_build || "")
          end

          def to_json_hash : NamedTuple
            {
              id:              id,
              name:            name,
              kind:            kind,
              status:          status,
              agent_version:   agent_version,
              arch:            arch,
              last_seen_at:    last_seen_at,
              behind_events:   behind_events,
              vm_count:        vm_count,
              connected:       connected,
              outdated:        outdated?,
              too_old:         too_old?,
              hardened:        !needs_hardening,
              s3_custom:       s3_custom,
              accepts_new_vms: accepts_new_vms,
              return_memory:   return_memory,
              cpu_mode:        cpu_mode,
            }
          end
        end

        def self.rows : Array(Row)
          defaults = Hotdish::HostHardening::Policy.defaults
          Hotdish.db.reader.query_all(<<-SQL) do |rs|
            SELECT h.id, h.name, h.kind, h.status, h.agent_version, h.arch, h.last_seen_at, h.behind_events,
              (SELECT COUNT(*) FROM vms WHERE vms.host_id = h.id), h.outdated,
              (h.s3_access_key IS NOT NULL AND h.s3_secret_key IS NOT NULL), COALESCE(h.s3_prefix, ''), h.cert_not_after, h.address, h.connected_from,
              h.hardening_checks, h.tailscale, h.hardening_overrides, h.hardening_choices_ok, h.accepts_new_vms, h.return_memory, h.cpu_mode,
              h.cpu_model, h.os_name, h.kernel_running, h.kernel_installed, h.agent_build
            FROM hosts h ORDER BY h.id
            SQL
            id = rs.read(Int64)
            name = rs.read(String)
            kind = rs.read(String)
            status = rs.read(String)
            version = rs.read(String?)
            arch = rs.read(String?)
            seen = rs.read(Int64?)
            behind = rs.read(Int64)
            vms = rs.read(Int64)
            flagged = rs.read(Int64) == 1
            custom = rs.read(Int64) == 1
            prefix = rs.read(String)
            expires = rs.read(Int64?)
            address = rs.read(String?)
            connected_from = rs.read(String?)
            checks = rs.read(String?)
            tailscale = rs.read(Int64?).try { |value| value == 1 }
            overrides = Hotdish::HostHardening::Policy.parse_overrides(rs.read(String?))
            choices_ok = rs.read(Int64) == 1
            accepts = rs.read(Int64) != 0
            return_memory = rs.read(Int64) != 0
            cpu_mode = rs.read(String?).try { |mode| mode if HostTypes::CPU_MODES.includes?(mode) }
            cpu_model = rs.read(String?)
            os_name = rs.read(String?)
            kernel_running = rs.read(String?)
            kernel_installed = rs.read(String?)
            agent_build = rs.read(String?)
            choices = begin
              Hotdish::HostHardening::Policy.resolve(defaults, overrides, tailscale, kind == "local" ? Hotdish::HostHardening::Policy.agent_port_for_local : 0)
            rescue Hotdish::HostHardening::ChoiceError
              nil
            end
            needs_hardening = Hotdish::HostHardening::Checklist.needs_hardening?(checks, choices)
            blocked = kind == "remote" && !checks.nil? && !choices_ok && !choices.nil? && !choices.factory?
            status = "reconnecting" if kind == "remote" && status == "offline" && !flagged && Remote::Controller.reconnecting?(id)
            Row.new(id, name, kind, status, version, arch, seen, behind, vms, Remote::Controller.registry.remote?(id).try(&.online?) || false, flagged, custom, prefix, expires, address, connected_from, needs_hardening, tailscale, blocked, accepts, return_memory, cpu_mode, cpu_model, os_name, kernel_running, kernel_installed, agent_build)
          end
        end

        def self.removal_error(row : Row, confirm : String) : String?
          return "The local host is the panel's own machine, so it can't be removed." if row.local?
          return "Type #{row.name} to confirm removing it." unless confirm == row.name
          return "#{row.name} still has #{row.vm_count} #{row.vm_count == 1 ? "VM" : "VMs"}. Delete or move them off it first." if row.vm_count > 0
          nil
        end
      end
    end
  end
end
