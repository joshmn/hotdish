require "kemal"
require "json"
require "../../vms/service"
require "../../vms/images"
require "../../vms/scripts"
require "../../vms/service/reinstall"
require "../../vms/password"
require "../../vms/limits"
require "../../firewalls"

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
        fields = from_form(env.params.body)
        from_json(env.params.json.transform_values { |value| JSON::Any.new(value) }).each { |key, value| fields[key] = value }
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
        VMPresenter.parse_datetime(raw)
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
        raw = text(fields, "host_id", "host")
        return unless raw
        return raw.to_i64 if raw.to_i64?
        Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", raw, as: Int64) || raise Hotdish::VMs::ValidationError.new("no host named #{raw}")
      end

      def self.existing_host_id(fields : Fields) : Int64
        id = host_id(fields)
        found = id && Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
        found || raise Hotdish::VMs::ValidationError.new("pick a host to move it to")
      end

      def self.image_id(fields : Fields) : Int64?
        raw = text(fields, "image_id", "image")
        return unless raw
        return raw.to_i64 if raw.to_i64?
        Hotdish::VMs::Images.find_by_name?(raw).try(&.id) || raise Hotdish::VMs::ValidationError.new("no image named #{raw}")
      end

      def self.script_ids(fields : Fields) : Array(Int64)
        items = list(fields, "script_ids") || list(fields, "scripts") || [text(fields, "script_id", "script")].compact
        items = items.reject { |item| item.downcase == "none" }
        return [] of Int64 if items.empty?
        scripts = Hotdish::VMs::Scripts.all
        items.map do |raw|
          next raw.to_i64 if raw.to_i64?
          scripts.find { |script| script.name == raw }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no startup script named #{raw}")
        end.uniq
      end

      def self.firewall_ids(fields : Fields) : Array(Int64)
        items = list(fields, "firewall_ids") || list(fields, "firewalls") || [] of String
        items = items.reject { |item| item.downcase == "none" }
        return [] of Int64 if items.empty?
        firewalls = Hotdish::Firewalls::Repo.all
        items.map do |raw|
          next raw.to_i64 if raw.to_i64?
          firewalls.find { |firewall| firewall.name.compare(raw, case_insensitive: true) == 0 }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no firewall named #{raw}")
        end.uniq
      end

      def self.address(fields : Fields) : String?
        mode = text(fields, "address_mode")
        return if mode == "auto"
        value = text(fields, "address", "ip")
        value = nil if value.try(&.downcase) == "auto"
        raise Hotdish::VMs::ValidationError.new("pick an address, or choose the next free one") if mode == "pick" && value.nil?
        value
      end

      def self.family(fields : Fields) : Int32?
        case text(fields, "family").try(&.downcase)
        when nil         then nil
        when "6", "ipv6" then 6
        when "4", "ipv4" then 4
        else                  raise Hotdish::VMs::ValidationError.new("family must be 4 or 6")
        end
      end

      def self.ip_version(fields : Fields) : String
        value = text(fields, "ip_version", "addresses").try(&.downcase) || "both"
        case value
        when "both", "ipv4", "ipv6" then value
        when "4"                    then "ipv4"
        when "6"                    then "ipv6"
        else                             raise Hotdish::VMs::ValidationError.new("ip_version must be both, ipv4 or ipv6")
        end
      end

      def self.ssh_key_ids(fields : Fields) : Array(Int64)?
        items = list(fields, "ssh_key_ids") || list(fields, "ssh_keys")
        if items.nil?
          return text(fields, "ssh_keys_sent") ? [] of Int64 : nil
        end
        return [] of Int64 if items.empty?
        keys = Hotdish::SSHKeys.all
        items.map do |raw|
          next raw.to_i64 if raw.to_i64?
          keys.find { |key| key.name.compare(raw, case_insensitive: true) == 0 }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no SSH key named #{raw}")
        end.uniq
      end

      def self.secret(fields : Fields, key : String) : String?
        value = fields[key]?
        value.is_a?(String) && !value.empty? ? value : nil
      end

      def self.password_choice(fields : Fields) : PasswordChoice
        mode = text(fields, "password_mode")
        return PasswordChoice.new if mode == "none"
        password = secret(fields, "password")
        password_hash = text(fields, "password_hash")
        generate = bool(text(fields, "generate_password"), false)
        if generate && mode.nil? && (password || password_hash)
          raise Hotdish::VMs::ValidationError.new("send only one of password, password_hash and generate_password")
        end
        if mode == "generate" || generate
          generated = Hotdish::VMs::Password.generate
          return PasswordChoice.new(password: generated, generated: generated)
        end
        if mode == "set"
          raise Hotdish::VMs::ValidationError.new("type a password") unless password
          if fields.has_key?("password_confirm") && secret(fields, "password_confirm") != password
            raise Hotdish::VMs::ValidationError.new("the two passwords don't match")
          end
        end
        PasswordChoice.new(password: password, password_hash: password_hash)
      end

      def self.create(fields : Fields, choice : PasswordChoice = password_choice(fields)) : Hotdish::VMs::Service::CreateParams
        Hotdish::VMs::Service::CreateParams.new(
          name: text(fields, "name") || "",
          host_id: host_id(fields),
          image_id: image_id(fields),
          vcpus: int32(text(fields, "vcpus", "cpu", "cpus"), "vCPUs") || Hotdish::Settings.int("vm.vcpus"),
          ram_mb: ram_mb(text(fields, "ram_mb", "ram")) || Hotdish::Settings.int("vm.ram_mb").to_i64,
          disk_gb: disk_gb(text(fields, "disk_gb", "disk")) || Hotdish::Settings.int("vm.disk_gb").to_i64,
          address: address(fields),
          ssh_key_ids: ssh_key_ids(fields),
          script_ids: script_ids(fields),
          baseline: bool(text(fields, "baseline"), Hotdish::Settings.bool("vm.baseline_default")),
          protected: bool(text(fields, "protected"), true),
          private_network_ids: private_network_ids(fields),
          firewall_ids: firewall_ids(fields),
          password: choice.password,
          password_hash: choice.password_hash,
          ssh_password: bool(text(fields, "ssh_password"), false),
          ip_version: ip_version(fields),
          address6: text(fields, "address6", "ipv6"),
          os: text(fields, "os"),
          extra_ipv4: int32(text(fields, "extra_ipv4"), "Extra IPv4 addresses") || 0,
          extra_ipv6: int32(text(fields, "extra_ipv6"), "Extra IPv6 addresses") || 0,
          extra_addresses: words(fields, "extra_addresses")
        )
      end

      def self.reinstall(fields : Fields) : Hotdish::VMs::Service::ReinstallParams
        sent_scripts = fields.has_key?("script_ids") || fields.has_key?("script_id") || fields.has_key?("script") || !text(fields, "scripts_sent").nil?
        baseline = text(fields, "baseline")
        Hotdish::VMs::Service::ReinstallParams.new(
          image_id: image_id(fields),
          os: text(fields, "os"),
          script_ids: sent_scripts ? script_ids(fields) : nil,
          baseline: baseline ? bool(baseline, true) : nil,
          ssh_key_ids: ssh_key_ids(fields),
          delete_disks: bool(text(fields, "delete_disks", "delete_extra_disks"), false)
        )
      end

      def self.private_network_ids(fields : Fields) : Array(Int64)
        items = list(fields, "private_network_ids") || list(fields, "private_networks") || [] of String
        return [] of Int64 if items.empty?
        networks = Hotdish::PrivateNetworks::Repo.all
        wanted_host = host_id(fields)
        items.map do |raw|
          next raw.to_i64 if raw.to_i64?
          found = networks.select { |network| network.name == raw && (wanted_host.nil? || network.host_id == wanted_host) }
          raise Hotdish::VMs::ValidationError.new("no private network named #{raw}") if found.empty?
          raise Hotdish::VMs::ValidationError.new("more than one host has a private network named #{raw}, name the host too") if found.size > 1
          found.first.id
        end.uniq
      end

      def self.resize(fields : Fields) : Resize
        Resize.new(
          vcpus: int32(text(fields, "vcpus", "cpu", "cpus"), "vCPUs"),
          ram_mb: ram_mb(text(fields, "ram_mb", "ram")),
          disk_gb: disk_gb(text(fields, "disk_gb", "disk")),
          restart: bool(text(fields, "restart"), false)
        )
      end

      def self.limits(fields : Fields, current : Hotdish::HostTypes::VmLimits) : Hotdish::HostTypes::VmLimits
        return Hotdish::HostTypes::VmLimits.new if bool(text(fields, "none"), false)
        values = Hotdish::VMs::Limits.to_hash(current)
        Hotdish::VMs::Limits::FIELDS.each do |field|
          next unless fields.has_key?(field.key)
          value = int(text(fields, field.key), field.label) || 0_i64
          raise Hotdish::VMs::ValidationError.new("#{field.label} can be at most #{field.max} #{field.unit}") if value > field.max
          raise Hotdish::VMs::ValidationError.new("#{field.label} can't be negative") if value < 0
          values[field.key] = value.to_i32
        end
        Hotdish::VMs::Limits.validate!(Hotdish::VMs::Limits.from_hash(values))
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
