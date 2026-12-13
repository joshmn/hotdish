require "levenshtein"

module Hotdish
  module Settings
    DEFAULTS = {
      "vm.username"                       => "",
      "vm.vcpus"                          => "2",
      "vm.ram_mb"                         => "2048",
      "vm.disk_gb"                        => "20",
      "vm.dns"                            => "1.1.1.1,9.9.9.9",
      "vm.dns6"                           => "2606:4700:4700::1111,2620:fe::fe",
      "vm.image"                          => "ubuntu-24.04",
      "vm.baseline_default"               => "true",
      "vm.move_port"                      => "8042",
      "vm.import_copy_mib"                => "50",
      "vm.watchdog"                       => "false",
      "vm.cpu_mode"                       => "host-model",
      "vm.limit_disk_read_mbps"           => "0",
      "vm.limit_disk_write_mbps"          => "0",
      "vm.limit_disk_read_iops"           => "0",
      "vm.limit_disk_write_iops"          => "0",
      "vm.limit_net_in_mbit"              => "0",
      "vm.limit_net_in_burst_mb"          => "0",
      "vm.limit_net_out_mbit"             => "0",
      "vm.limit_net_out_burst_mb"         => "0",
      "iso.folder"                        => "",
      "host.bridge"                       => "br0",
      "host.virt_type"                    => "auto",
      "capacity.disk_overcommit"          => "1.5",
      "capacity.disk_min_free_percent"    => "10",
      "capacity.ram_reserve_mb"           => "2048",
      "capacity.ram_overcommit"           => "1.0",
      "capacity.vcpu_ratio"               => "4.0",
      "audit.retention_days"              => "365",
      "terminal.recording_retention_days" => "30",
      "terminal.idle_minutes"             => "30",
      "s3.provider"                       => "",
      "s3.endpoint"                       => "",
      "s3.region"                         => "us-east-1",
      "s3.bucket"                         => "",
      "s3.prefix"                         => "hotdish",
      "s3.path_style"                     => "false",
      "smtp.host"                         => "",
      "smtp.port"                         => "587",
      "smtp.tls"                          => "starttls",
      "smtp.username"                     => "",
      "smtp.from"                         => "",
      "smtp.recipients"                   => "",
      "tailscale.tailnet"                 => "-",
      "tailscale.tags"                    => "tag:hotdish",
      "tailscale.oauth_client_id"         => "",
      "tailscale.panel_address"           => "true",
      "tailscale.panel_name"              => "hotdish",
      "auth.tailscale.enabled"            => "false",
      "auth.tailscale.username"           => "",
      "auth.tailscale.allowed_logins"     => "",
      "auth.tailscale.blocked_logins"     => "",
      "auth.tailscale.policy"             => "allowlist",
      "auth.oidc.enabled"                 => "false",
      "auth.oidc.issuer"                  => "",
      "auth.oidc.client_id"               => "",
      "auth.oidc.callback_url"            => "",
      "auth.oidc.identity_claim"          => "sub",
      "auth.oidc.token_auth_method"       => "client_secret_basic",
      "auth.oidc.username"                => "",
      "auth.oidc.policy"                  => "allowlist",
      "auth.oidc.allowed_logins"          => "",
      "auth.oidc.blocked_logins"          => "",
      "deadman.url"                       => "",
      "deadman.interval_seconds"          => "60",
      "signoz.endpoint"                   => "",
      "backup.age_key_confirmed"          => "false",
      "backup.window_start_hour"          => "1",
      "backup.window_end_hour"            => "6",
      "backup.full_every_days"            => "7",
      "backup.copy_method"                => "host",
      "backup.frequency"                  => "daily",
      "backup.hour"                       => "3",
      "backup.weekday"                    => "0",
      "backup.keep_daily"                 => "7",
      "backup.keep_weekly"                => "4",
      "backup.keep_monthly"               => "0",
      "backup.max_age_days"               => "",
      "backup.max_size_gb"                => "",
      "backup.warn_total_gb"              => "",
      "alerts.renotify_hours"             => "4",
      "images.refresh_weekday"            => "0",
      "images.refresh_hour"               => "4",
      "db_backup.hour"                    => "2",
      "db_backup.keep"                    => "14",
      "snapshot.frequency"                => "off",
      "snapshot.hour"                     => "2",
      "snapshot.minute"                   => "0",
      "snapshot.weekday"                  => "0",
      "snapshot.running_only"             => "true",
      "snapshot.keep"                     => "3",
      "snapshot.max_age_days"             => "7",
      "snapshot.max_gb"                   => "0",
      "agent.connect"                     => "tailscale",
      "agent.heartbeat_seconds"           => "15",
      "agent.sample_seconds"              => "2",
      "jobs.heavy_per_host"               => "2",
      "panel.public"                      => "false",
      "panel.trusted_proxies"             => "",
      "hardening.auto"                    => "true",
      "hardening.ssh_listen"              => "tailscale",
      "hardening.ssh_allow"               => "",
      "hardening.ssh_keys_only"           => "true",
      "hardening.firewall"                => "tailscale",
      "hardening.firewall_allow"          => "",
      "hardening.kernel"                  => "true",
      "hardening.logs"                    => "true",
      "hardening.updates"                 => "true",
      "hardening.time_sync"               => "true",
      "hardening.libvirt_guests"          => "true",
      "hardening.tailscale_ssh"           => "true",
    }

    SECRETS = Set{
      "s3.access_key",
      "s3.secret_key",
      "smtp.password",
      "tailscale.auth_key",
      "tailscale.api_token",
      "tailscale.oauth_client_secret",
      "auth.cookie_key",
      "auth.oidc.client_secret",
      "signoz.ingestion_key",
    }

    OPTIONAL = Set{"agent.listen", "agent.public_url", "agent.tls_names", "terminal.recording_max_mb"}

    @@overrides = {} of Fiber => Hash(String, String)
    @@overrides_mutex = Mutex.new

    def self.with_overrides(values : Hash(String, String), &)
      fiber = Fiber.current
      @@overrides_mutex.synchronize { @@overrides[fiber] = values }
      begin
        yield
      ensure
        @@overrides_mutex.synchronize { @@overrides.delete(fiber) }
      end
    end

    private def self.override(key : String) : String?
      return if @@overrides.empty?
      @@overrides_mutex.synchronize { @@overrides[Fiber.current]?.try(&.[key]?) }
    end

    def self.secret?(key : String) : Bool
      SECRETS.includes?(key)
    end

    def self.known?(key : String) : Bool
      DEFAULTS.has_key?(key) || secret?(key) || OPTIONAL.includes?(key)
    end

    def self.closest(key : String) : String?
      Levenshtein.find(key, DEFAULTS.keys + SECRETS.to_a + OPTIONAL.to_a)
    end

    def self.stored?(key : String) : Bool
      Hotdish.db.reader.query_one?("SELECT 1 FROM settings WHERE key = ?", key, as: Int32) == 1
    end

    def self.get(key : String) : String?
      raise ArgumentError.new("#{key} is a secret, use Settings.secret") if secret?(key)
      if value = override(key)
        return value
      end
      Hotdish.db.reader.query_one?("SELECT value FROM settings WHERE key = ?", key, as: String) || DEFAULTS[key]?
    end

    def self.get(key : String, default : String) : String
      get(key) || default
    end

    def self.string(key : String) : String
      get(key) || ""
    end

    def self.int(key : String) : Int32
      string(key).to_i? || DEFAULTS[key]?.try(&.to_i?) || 0
    end

    def self.float(key : String) : Float64
      string(key).to_f? || DEFAULTS[key]?.try(&.to_f?) || 0.0
    end

    def self.bool(key : String) : Bool
      string(key) == "true"
    end

    def self.list(key : String) : Array(String)
      string(key).split(/[\s,]+/).reject(&.empty?)
    end

    def self.secret(key : String) : String?
      raise ArgumentError.new("#{key} is not a secret") unless secret?(key)
      if value = override(key)
        return value
      end
      stored = Hotdish.db.reader.query_one?("SELECT value FROM settings WHERE key = ? AND encrypted = 1", key, as: String)
      stored.try { |encrypted| Hotdish.secret_box.decrypt(encrypted) }
    end

    def self.secret_set?(key : String) : Bool
      Hotdish.db.reader.query_one?("SELECT 1 FROM settings WHERE key = ? AND encrypted = 1", key, as: Int32) == 1
    end

    def self.set(key : String, value : String) : Nil
      raise ArgumentError.new("#{key} is a secret, use Settings.set_secret") if secret?(key)
      upsert(key, value, false)
    end

    def self.set_secret(key : String, value : String) : Nil
      raise ArgumentError.new("#{key} is not a secret") unless secret?(key)
      upsert(key, Hotdish.secret_box.encrypt(value), true)
    end

    def self.delete(key : String) : Nil
      Hotdish.db.writer.exec("DELETE FROM settings WHERE key = ?", key)
    end

    def self.all_plain : Hash(String, String)
      stored = {} of String => String
      Hotdish.db.reader.query_each("SELECT key, value FROM settings WHERE encrypted = 0") do |rs|
        stored[rs.read(String)] = rs.read(String)
      end
      DEFAULTS.merge(stored)
    end

    private def self.upsert(key : String, value : String, encrypted : Bool) : Nil
      Hotdish.db.writer.exec(<<-SQL, key, value, encrypted ? 1 : 0)
        INSERT INTO settings (key, value, encrypted, updated_at) VALUES (?, ?, ?, unixepoch())
        ON CONFLICT (key) DO UPDATE SET value = excluded.value, encrypted = excluded.encrypted, updated_at = excluded.updated_at
        SQL
    end
  end
end
