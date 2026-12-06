require "digest/sha256"
require "./settings"
require "./vms/vm"
require "./vms/guest_os"

module Hotdish
  module GuestIntegrations
    class Error < VMs::Error
    end

    record StagedFile, name : String, content : String, mode : Int32 = 0o600

    record State, vm_id : Int64, integration : String, installed_at : Int64, version : String, fingerprint : String do
      include JSON::Serializable
    end

    abstract class Integration
      abstract def id : String
      abstract def title : String
      abstract def summary : String
      abstract def version : String
      abstract def settings_card : String
      abstract def configured? : Bool
      abstract def settings_fingerprint : String
      abstract def staged_files(vm : VMs::VM, host_name : String) : Array(StagedFile)
      abstract def install_script : String
      abstract def remove_script : String

      def families : Array(String)
        ["ubuntu"]
      end

      def secrets : Array(String)
        [] of String
      end

      def fingerprint : String
        Digest::SHA256.hexdigest("#{version}\n#{settings_fingerprint}")[0, 16]
      end

      def unsupported_reason(vm : VMs::VM) : String?
        profile = VMs::GuestOs.profile_for(vm)
        return if profile && families.includes?(profile.family)
        names = families.map { |family| OsProfiles.families.find { |(key, _)| key == family }.try(&.[1]) || family }
        "#{title} only installs on #{names.join(" and ")} VMs for now"
      end

      def settings_path : String
        "/system/integrations/#{settings_card}"
      end
    end

    enum Status
      Unavailable
      NotConfigured
      NotInstalled
      Installed
      Outdated
    end

    record Row, integration : Integration, status : Status, state : State?, reason : String?

    def self.all : Array(Integration)
      REGISTRY
    end

    def self.find?(id : String) : Integration?
      REGISTRY.find { |integration| integration.id == id }
    end

    def self.find!(id : String) : Integration
      find?(id) || raise VMs::NotFoundError.new("there's no integration called #{id}")
    end

    def self.state?(vm_id : Int64, id : String) : State?
      Hotdish.db.reader.query_one?(
        "SELECT vm_id, integration, installed_at, version, fingerprint FROM vm_integrations WHERE vm_id = ? AND integration = ?", vm_id, id
      ) { |rs| State.new(rs.read(Int64), rs.read(String), rs.read(Int64), rs.read(String), rs.read(String)) }
    end

    def self.states(vm_id : Int64) : Array(State)
      Hotdish.db.reader.query_all(
        "SELECT vm_id, integration, installed_at, version, fingerprint FROM vm_integrations WHERE vm_id = ? ORDER BY integration", vm_id
      ) { |rs| State.new(rs.read(Int64), rs.read(String), rs.read(Int64), rs.read(String), rs.read(String)) }
    end

    def self.mark_installed(vm_id : Int64, integration : Integration, fingerprint : String = integration.fingerprint, now : Int64 = Time.utc.to_unix) : Nil
      Hotdish.db.writer.exec(<<-SQL, vm_id, integration.id, now, integration.version, fingerprint)
        INSERT INTO vm_integrations (vm_id, integration, installed_at, version, fingerprint) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (vm_id, integration) DO UPDATE SET installed_at = excluded.installed_at, version = excluded.version, fingerprint = excluded.fingerprint
        SQL
    end

    def self.forget(vm_id : Int64, id : String) : Nil
      Hotdish.db.writer.exec("DELETE FROM vm_integrations WHERE vm_id = ? AND integration = ?", vm_id, id)
    end

    def self.forget_all(vm_id : Int64) : Nil
      Hotdish.db.writer.exec("DELETE FROM vm_integrations WHERE vm_id = ?", vm_id)
    end

    def self.row(vm : VMs::VM, integration : Integration) : Row
      state = state?(vm.id, integration.id)
      reason = integration.unsupported_reason(vm)
      status = if state
                 integration.configured? && state.fingerprint != integration.fingerprint ? Status::Outdated : Status::Installed
               elsif reason
                 Status::Unavailable
               elsif !integration.configured?
                 Status::NotConfigured
               else
                 Status::NotInstalled
               end
      Row.new(integration, status, state, reason)
    end

    def self.rows(vm : VMs::VM) : Array(Row)
      REGISTRY.map { |integration| row(vm, integration) }
    end
  end
end

require "./guest_integrations/signoz"

module Hotdish
  module GuestIntegrations
    REGISTRY = [Signoz.new] of Integration
  end
end
