require "../params"

module Hotdish
  module Web
    module Forms
      record CreateForm,
        name : String,
        host_id : Int64?,
        image_id : Int64?,
        vcpus : String,
        ram : String,
        disk : String,
        address : String?,
        ssh_key_ids : Array(Int64)?,
        script_ids : Array(Int64),
        baseline : Bool,
        protected : Bool,
        private_network_ids : Array(Int64) = [] of Int64,
        firewall_ids : Array(Int64) = [] of Int64,
        password_mode : String = "none",
        ssh_password : Bool = false,
        ip_version : String = "both",
        address6 : String? = nil,
        os : String = Hotdish::OsProfiles::DEFAULT_ID,
        extra_ipv4 : String = "",
        extra_ipv6 : String = "" do
        PASSWORD_MODES = {"none", "set", "generate"}

        def self.defaults : Forms::CreateForm
          image = Hotdish::VMs::Images.find_by_name?(Hotdish::Settings.string("vm.image")) || Hotdish::VMs::Images.enabled.first?
          os = Hotdish::VMs::Systems.default_id
          os = Hotdish::OsProfiles::DEFAULT_ID unless Hotdish::VMs::Systems.find?(os)
          new("", nil, image.try(&.id), Hotdish::Settings.int("vm.vcpus").to_s,
            Params.mb_label(Hotdish::Settings.int("vm.ram_mb").to_i64), Params.gb_label(Hotdish::Settings.int("vm.disk_gb").to_i64),
            nil, nil, [] of Int64, Hotdish::Settings.bool("vm.baseline_default"), true, os: os)
        end

        def self.from_fields(fields : Params::Fields) : Forms::CreateForm
          base = defaults
          ids = Params.list(fields, "ssh_key_ids").try(&.compact_map(&.to_i64?))
          ids = [] of Int64 if ids.nil? && Params.text(fields, "ssh_keys_sent")
          address = Params.text(fields, "address_mode") == "auto" ? nil : Params.text(fields, "address")
          new(
            Params.text(fields, "name") || "",
            Params.text(fields, "host_id").try(&.to_i64?),
            Params.text(fields, "image_id").try(&.to_i64?) || base.image_id,
            Params.text(fields, "vcpus") || base.vcpus,
            Params.text(fields, "ram") || base.ram,
            Params.text(fields, "disk") || base.disk,
            address,
            ids,
            (Params.list(fields, "script_ids") || [Params.text(fields, "script_id")].compact).compact_map(&.to_i64?),
            Params.bool_or(Params.text(fields, "baseline"), base.baseline),
            Params.bool_or(Params.text(fields, "protected"), true),
            (Params.list(fields, "private_network_ids") || [] of String).compact_map(&.to_i64?),
            (Params.list(fields, "firewall_ids") || [] of String).compact_map(&.to_i64?),
            Params.text(fields, "password_mode").try { |mode| mode if PASSWORD_MODES.includes?(mode) } || "none",
            Params.bool_or(Params.text(fields, "ssh_password"), false),
            {"both", "ipv4", "ipv6"}.includes?(Params.text(fields, "ip_version")) ? Params.text(fields, "ip_version").not_nil! : "both",
            Params.text(fields, "address6"),
            Params.text(fields, "os") || base.os,
            Params.text(fields, "extra_ipv4") || "",
            Params.text(fields, "extra_ipv6") || ""
          )
        end
      end
    end
  end
end
