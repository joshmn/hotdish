require "./params/references"
require "./params/address_input"
require "./params/create_vm_input"
require "./params/reinstall_input"
require "./params/resize_input"
require "./params/limits_input"
require "./params/password_input"

require "./framework"
require "json"
require "../vms/service"
require "../vms/images"
require "../vms/scripts"
require "../vms/service/reinstall"
require "../vms/password"
require "../vms/limits"
require "../firewalls"

module Hotdish
  module Web
    module Params
      alias Fields = Hash(String, String | Array(String))

      record Resize, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool
      record PasswordChoice, password : String? = nil, password_hash : String? = nil, generated : String? = nil

      MAX_COMMAND_BYTES = 16_384
      SIZE_PATTERN      = /\A\s*(\d+(?:\.\d+)?)\s*([a-zA-Z]*)\s*\z/
      TRUE_VALUES       = ["1", "true", "on", "yes", "y"]
      FALSE_VALUES      = ["0", "false", "off", "no", "n"]
      UNIT_MB           = {
        "k" => 1.0 / 1024, "kb" => 1.0 / 1024, "kib" => 1.0 / 1024,
        "m" => 1.0, "mb" => 1.0, "mib" => 1.0,
        "g" => 1024.0, "gb" => 1024.0, "gib" => 1024.0,
        "t" => 1_048_576.0, "tb" => 1_048_576.0, "tib" => 1_048_576.0,
      }

      def self.from_form(body : HTTP::Params) : Fields
        fields = Fields.new
        body.each do |key, value|
          if key.ends_with?("[]")
            name = key.rchop("[]")
            existing = fields[name]?
            list = existing.is_a?(Array(String)) ? existing : [] of String
            list << value
            fields[name] = list
          else
            fields[key] = value
          end
        end
        fields
      end

      def self.from_json(json : Hash(String, JSON::Any)) : Fields
        fields = Fields.new
        json.each do |key, value|
          if items = value.as_a?
            fields[key] = items.compact_map { |item| scalar(item) }
          elsif text = scalar(value)
            fields[key] = text
          end
        end
        fields
      end

      def self.from_request(env : HTTP::Server::Context) : Fields
        fields = from_form(RequestData.form(env))
        from_json(RequestData.json(env)).each { |key, value| fields[key] = value }
        fields
      end

      private def self.scalar(value : JSON::Any) : String?
        case raw = value.raw
        when String
          raw
        when Int64, Float64, Bool
          raw.to_s
        end
      end

      def self.text(fields : Fields, *keys : String) : String?
        keys.each do |key|
          value = fields[key]?
          next unless value.is_a?(String)
          stripped = value.strip
          return stripped unless stripped.empty?
        end
        nil
      end

      def self.list(fields : Fields, key : String) : Array(String)?
        case value = fields[key]?
        when Array(String)
          value.map(&.strip).reject(&.empty?)
        when String
          value.split(',').map(&.strip).reject(&.empty?)
        end
      end

      def self.words(fields : Fields, key : String) : Array(String)
        case value = fields[key]?
        when Array(String)
          value.flat_map(&.split(/[,\s]+/)).reject(&.empty?)
        when String
          value.split(/[,\s]+/).reject(&.empty?)
        else
          [] of String
        end
      end

      def self.int(raw : String?, label : String) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        text.to_i64? || raise Hotdish::VMs::ValidationError.new("#{label} must be a whole number")
      end

      def self.int32(raw : String?, label : String) : Int32?
        value = int(raw, label)
        return unless value
        raise Hotdish::VMs::ValidationError.new("#{label} must be between 0 and 1000000") if value < 0 || value > 1_000_000
        value.to_i32
      end

      def self.flag(fields : Fields, key : String) : Bool?
        return bool(text(fields, key), false) if fields.has_key?(key)
        return false if fields.has_key?("#{key}_shown")
        nil
      end

      def self.restart_at(fields : Fields) : Time?
        raw = text(fields, "at") || return nil
        Time::Format::RFC_3339.parse(raw)
      rescue Time::Format::Error
        Presenters::VMPresenter.parse_datetime(raw)
      end

      def self.bool(raw : String?, default : Bool) : Bool
        text = raw.try(&.strip.downcase)
        return default if text.nil? || text.empty?
        return true if TRUE_VALUES.includes?(text)
        return false if FALSE_VALUES.includes?(text)
        raise Hotdish::VMs::ValidationError.new("#{raw} isn't yes or no")
      end

      def self.bool_or(raw : String?, default : Bool) : Bool
        text = raw.try(&.strip.downcase)
        return true if TRUE_VALUES.includes?(text)
        return false if FALSE_VALUES.includes?(text)
        default
      end

      def self.size_mb(raw : String, default_unit : String, label : String) : Float64
        match = SIZE_PATTERN.match(raw)
        raise Hotdish::VMs::ValidationError.new("#{label} should be a size like 4G or 512M") unless match
        unit = match[2].downcase
        unit = default_unit if unit.empty?
        factor = UNIT_MB[unit]? || raise Hotdish::VMs::ValidationError.new("#{label} should be a size like 4G or 512M")
        value = match[1].to_f * factor
        raise Hotdish::VMs::ValidationError.new("#{label} has to be more than zero") unless value > 0
        raise Hotdish::VMs::ValidationError.new("#{label} is too large") if value > 1.0e9
        value
      end

      def self.ram_mb(raw : String?) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        size_mb(text, "m", "RAM").round.to_i64
      end

      def self.disk_gb(raw : String?) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        (size_mb(text, "g", "Disk") / 1024).ceil.to_i64
      end

      def self.mb_label(mb : Int64) : String
        mb > 0 && mb % 1024 == 0 ? "#{mb // 1024}G" : "#{mb}M"
      end

      def self.gb_label(gb : Int64) : String
        "#{gb}G"
      end

      def self.ram_text(raw : String) : String
        (mb = ram_mb(raw)) ? size_text(mb) : raw
      rescue Hotdish::VMs::ValidationError
        raw
      end

      def self.disk_text(raw : String) : String
        (gb = disk_gb(raw)) ? "#{gb} GB" : raw
      rescue Hotdish::VMs::ValidationError
        raw
      end

      def self.size_text(mb : Int64) : String
        mb >= 1024 ? "#{(mb / 1024.0).round(1).to_s.chomp(".0")} GB" : "#{mb} MB"
      end

      def self.host_id(fields : Fields) : Int64?
        References.new.host_id(fields)
      end

      def self.existing_host_id(fields : Fields) : Int64
        References.new.existing_host_id(fields)
      end

      def self.image_id(fields : Fields) : Int64?
        References.new.image_id(fields)
      end

      def self.script_ids(fields : Fields) : Array(Int64)
        References.new.script_ids(fields)
      end

      def self.firewall_ids(fields : Fields) : Array(Int64)
        References.new.firewall_ids(fields)
      end

      def self.address(fields : Fields) : String?
        AddressInput.new.address(fields)
      end

      def self.family(fields : Fields) : Int32?
        AddressInput.new.family(fields)
      end

      def self.ip_version(fields : Fields) : String
        AddressInput.new.ip_version(fields)
      end

      def self.ssh_key_ids(fields : Fields) : Array(Int64)?
        References.new.ssh_key_ids(fields)
      end

      def self.secret(fields : Fields, key : String) : String?
        PasswordInput.new.secret(fields, key)
      end

      def self.password_choice(fields : Fields) : PasswordChoice
        PasswordInput.new.password_choice(fields)
      end

      def self.create(fields : Fields, choice : PasswordChoice = password_choice(fields)) : Hotdish::VMs::Service::CreateParams
        CreateVmInput.new.create(fields, choice)
      end

      def self.reinstall(fields : Fields) : Hotdish::VMs::Service::ReinstallParams
        ReinstallInput.new.reinstall(fields)
      end

      def self.private_network_ids(fields : Fields) : Array(Int64)
        References.new.private_network_ids(fields)
      end

      def self.resize(fields : Fields) : Resize
        ResizeInput.new.resize(fields)
      end

      def self.limits(fields : Fields, current : Hotdish::HostTypes::VmLimits) : Hotdish::HostTypes::VmLimits
        LimitsInput.new.limits(fields, current)
      end

      def self.confirm_name(fields : Fields) : String
        text(fields, "confirm_name", "typed_name") || ""
      end

      def self.command(fields : Fields) : String
        value = fields["command"]?
        command = value.is_a?(String) ? value : ""
        raise Hotdish::VMs::ValidationError.new("type a command to run") if command.strip.empty?
        raise Hotdish::VMs::ValidationError.new("commands can be at most #{MAX_COMMAND_BYTES // 1024} KB") if command.bytesize > MAX_COMMAND_BYTES
        command
      end
    end
  end
end
