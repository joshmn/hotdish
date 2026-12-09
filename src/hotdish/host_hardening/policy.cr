require "json"
require "../settings"
require "./choices"

module Hotdish
  module HostHardening
    module Policy
      SETTINGS = {
        "ssh_listen"     => "hardening.ssh_listen",
        "ssh_allow"      => "hardening.ssh_allow",
        "ssh_keys_only"  => "hardening.ssh_keys_only",
        "firewall"       => "hardening.firewall",
        "firewall_allow" => "hardening.firewall_allow",
        "kernel"         => "hardening.kernel",
        "logs"           => "hardening.logs",
        "updates"        => "hardening.updates",
        "time_sync"      => "hardening.time_sync",
        "libvirt_guests" => "hardening.libvirt_guests",
      }

      BOOLEANS = ["ssh_keys_only", "kernel", "logs", "updates", "time_sync", "libvirt_guests"]

      LABELS = {
        "ssh_listen"     => "SSH listens on",
        "ssh_keys_only"  => "SSH keys only",
        "firewall"       => "Host firewall",
        "kernel"         => "Kernel network settings",
        "logs"           => "Keep logs, capped at 2 GB",
        "updates"        => "Automatic security updates",
        "time_sync"      => "Time sync",
        "libvirt_guests" => "Shut VMs down cleanly on reboot",
      }

      SSH_LISTEN_LABELS = {
        "tailscale" => "Tailscale only",
        "allowlist" => "Only from these IPs",
        "anywhere"  => "Anywhere",
        "closed"    => "Nowhere, SSH is closed",
      }

      FIREWALL_LABELS = {
        "tailscale" => "Only Tailscale and replies",
        "extra"     => "Also allow these",
        "off"       => "Off",
      }

      def self.auto? : Bool
        Settings.bool("hardening.auto")
      end

      def self.tailscale_ssh? : Bool
        Settings.bool("hardening.tailscale_ssh")
      end

      def self.defaults : Hash(String, String)
        SETTINGS.to_h { |key, setting| {key, Settings.string(setting)} }
      end

      def self.overrides(host_id : Int64) : Hash(String, String)
        raw = Hotdish.db.reader.query_one?("SELECT hardening_overrides FROM hosts WHERE id = ?", host_id, as: String?)
        parse_overrides(raw)
      end

      def self.parse_overrides(raw : String?) : Hash(String, String)
        return {} of String => String if raw.nil? || raw.empty?
        Hash(String, String).from_json(raw).select { |key, _| SETTINGS.has_key?(key) }
      rescue JSON::ParseException | TypeCastError
        {} of String => String
      end

      def self.save_overrides(host_id : Int64, values : Hash(String, String)) : Nil
        clean = values.select { |key, _| SETTINGS.has_key?(key) }
        Hotdish.db.writer.exec("UPDATE hosts SET hardening_overrides = ? WHERE id = ?", clean.empty? ? nil : clean.to_json, host_id)
      end

      def self.host_tailscale(host_id : Int64) : Bool?
        value = Hotdish.db.reader.query_one?("SELECT tailscale FROM hosts WHERE id = ?", host_id, as: Int64?)
        value.nil? ? nil : value == 1
      end

      def self.local?(host_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT kind FROM hosts WHERE id = ?", host_id, as: String) == "local"
      end

      def self.panel_host?(host_id : Int64) : Bool
        Settings.string("panel.move.host_id") == host_id.to_s
      end

      def self.agent_port_for_local : Int32
        return 0 unless Settings.string("agent.connect") == "public"
        listen = Settings.string("agent.listen").strip
        return 8041 if listen.empty?
        listen.rpartition(':')[2].to_i? || 8041
      end

      def self.build(values : Hash(String, String), agent_port : Int32 = 0) : Choices
        Choices.new(
          ssh_listen: values["ssh_listen"]? || "tailscale",
          ssh_allow: Choices.parse_addresses(values["ssh_allow"]? || ""),
          ssh_keys_only: values["ssh_keys_only"]? != "false",
          firewall: values["firewall"]? || "tailscale",
          firewall_allow: Choices.parse_firewall(values["firewall_allow"]? || ""),
          kernel: values["kernel"]? != "false",
          logs: values["logs"]? != "false",
          updates: values["updates"]? != "false",
          time_sync: values["time_sync"]? != "false",
          libvirt_guests: values["libvirt_guests"]? != "false",
          agent_port: agent_port,
        )
      end

      def self.panel_choices : Choices
        build(defaults)
      rescue ChoiceError
        Choices.new
      end

      def self.resolve(defaults : Hash(String, String), overrides : Hash(String, String), tailscale : Bool?, agent_port : Int32 = 0) : Choices
        values = defaults.merge(overrides)
        if values["ssh_listen"]? == "tailscale" && tailscale == false && !overrides.has_key?("ssh_listen")
          values["ssh_listen"] = "anywhere"
        end
        build(values, agent_port)
      end

      def self.effective(host_id : Int64) : Choices
        resolve(defaults, overrides(host_id), host_tailscale(host_id), local?(host_id) || panel_host?(host_id) ? agent_port_for_local : 0)
      rescue ChoiceError
        Choices.new
      end

      def self.validate(values : Hash(String, String), tailscale : Bool? = nil) : Array(String)
        errors = [] of String
        begin
          build(values).validate!(tailscale)
        rescue error : ChoiceError
          errors << (error.message || "those choices don't work together")
        end
        errors
      end

      def self.normalize(key : String, raw : String) : String
        case key
        when "ssh_allow"      then Choices.parse_addresses(raw).join("\n")
        when "firewall_allow" then Choices.parse_firewall(raw).join("\n")
        when "ssh_listen"
          raise ChoiceError.new("pick how SSH should listen") unless SSH_LISTEN.includes?(raw)
          raw
        when "firewall"
          raise ChoiceError.new("pick what the firewall should do") unless FIREWALL.includes?(raw)
          raw
        else
          raw == "true" ? "true" : "false"
        end
      end

      def self.describe(key : String, value : String) : String
        case key
        when "ssh_listen" then SSH_LISTEN_LABELS[value]? || value
        when "firewall"   then FIREWALL_LABELS[value]? || value
        else                   value == "true" ? "On" : "Off"
        end
      end
    end
  end
end
