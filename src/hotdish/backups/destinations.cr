require "./s3_targets"
require "./storage"

module Hotdish
  module Backups
    module Destinations
      alias Target = HostTypes::BackupTarget
      record Choice, id : Int64, name : String, kind : String, default : Bool, transfer : HostTypes::TransferOptions
      FEATURE = "backup_destinations"

      def self.choices : Array(Choice)
        Hotdish.db.reader.query_all("SELECT id, name, kind, use_by_default, transfer FROM backup_destinations ORDER BY id") do |rs|
          Choice.new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64) == 1, HostTypes::TransferOptions.from_json(rs.read(String)))
        end.reject { |row| row.id == 0 && !S3.target? }
      end

      def self.override_ids(vm_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT destination_id FROM vm_backup_destinations WHERE vm_id = ? ORDER BY destination_id", vm_id, as: Int64)
      end

      def self.selected(vm_id : Int64? = nil) : Array(Int64)
        if vm_id
          ids = override_ids(vm_id)
          return ids unless ids.empty?
        end
        choices.select(&.default).map(&.id)
      end

      def self.select(ids : Array(Int64), actor : Audit::Actor, vm_id : Int64? = nil) : Nil
        raise ValidationError.new("Choose at least one default destination.") if ids.empty? && !vm_id
        raise ValidationError.new("Choose a configured destination.") unless (ids - choices.map(&.id)).empty?
        Hotdish.db.transaction do |conn|
          if vm_id
            conn.exec("DELETE FROM vm_backup_destinations WHERE vm_id = ?", vm_id)
            ids.uniq.each { |id| conn.exec("INSERT INTO vm_backup_destinations VALUES (?, ?)", vm_id, id) }
          else
            conn.exec("UPDATE backup_destinations SET use_by_default = 0")
            ids.uniq.each { |id| conn.exec("UPDATE backup_destinations SET use_by_default = 1 WHERE id = ?", id) }
          end
        end
        Audit.record("backup.destinations", actor, target: vm_id ? "vm:#{vm_id}" : "defaults", details: {"ids" => ids.join(",")})
        Remote::Controller.push_config_all
      end

      private def self.validate(kind : String, config : HostTypes::SftpTarget) : Nil
        SftpClient.validate(config)
        raise ValidationError.new("Choose SFTP or rsync.net.") unless {"sftp", "rsync.net"}.includes?(kind)
        raise ValidationError.new("Use the hostname rsync.net assigned to your account.") if kind == "rsync.net" && !config.host.ends_with?(".rsync.net")
      end

      private def self.validate(kind : String, config : HostTypes::S3Target) : Nil
        raise ValidationError.new("Enter the bucket and both keys.") if kind != "s3" || config.bucket.empty? || config.access_key.empty? || config.secret_key.empty?
        uri = S3::Endpoint.base(config)
        if !{"http", "https"}.includes?(uri.scheme) || uri.user || uri.password
          raise ValidationError.new("Use an HTTP or HTTPS endpoint without credentials.")
        end
      end

      private def self.same_location?(target : Target, config : HostTypes::S3Target) : Bool
        bucket = target.s3 || return false
        bucket.bucket == config.bucket && bucket.prefix == config.prefix && S3::Endpoint.base(bucket) == S3::Endpoint.base(config)
      end

      private def self.same_location?(target : Target, config : HostTypes::SftpTarget) : Bool
        server = target.sftp || return false
        server.host == config.host && server.port == config.port && server.user == config.user && server.directory == config.directory
      end

      def self.add(name : String, kind : String, config : HostTypes::SftpTarget | HostTypes::S3Target, actor : Audit::Actor) : Int64
        name = name.strip
        raise ValidationError.new("Give the destination a name of up to 80 characters.") unless name.size.in?(1..80)
        validate(kind, config)
        choices.each do |choice|
          target = resolve(choice.id)
          if same_location?(target, config)
            raise ValidationError.new("That folder is already configured as #{choice.name}.")
          end
        end
        first = choices.empty?
        sealed = Hotdish.secret_box.encrypt(config.to_json)
        id = Hotdish.db.transaction do |conn|
          raise ValidationError.new("That destination name is taken.") if conn.query_one?("SELECT id FROM backup_destinations WHERE name = ?", name, as: Int64)
          conn.exec("UPDATE backup_destinations SET use_by_default = 0") if first
          conn.exec("INSERT INTO backup_destinations (name, kind, config, use_by_default) VALUES (?, ?, ?, ?)", name, kind, sealed, first ? 1 : 0).last_insert_id
        end
        Audit.record("backup.destination_added", actor, target: "destination:#{id}", details: {"name" => name, "kind" => kind})
        Remote::Controller.push_config_all if first
        id
      end

      def self.remove(id : Int64, confirm : String, actor : Audit::Actor) : Nil
        raise ValidationError.new("Use the S3 settings to change the original bucket.") if id == 0
        Hotdish.db.transaction do |conn|
          name = conn.query_one?("SELECT name FROM backup_destinations WHERE id = ?", id, as: String)
          raise ValidationError.new("Type the destination name to confirm.") unless name == confirm
          if conn.query_one?("SELECT id FROM backup_destinations WHERE id = ? AND use_by_default = 1", id, as: Int64) || conn.query_one?("SELECT vm_id FROM vm_backup_destinations WHERE destination_id = ?", id, as: Int64)
            raise ValidationError.new("Remove this destination from the defaults and VM selections first.")
          end
          if conn.query_one?("SELECT backup_id FROM backup_copies WHERE destination_id = ? AND status IN ('running','succeeded')", id, as: Int64)
            raise ValidationError.new("Backups still use this destination. Keep it for restores.")
          end
          conn.exec("DELETE FROM backup_copies WHERE destination_id = ?", id)
          conn.exec("DELETE FROM backup_destinations WHERE id = ?", id)
        end
        Audit.record("backup.destination_removed", actor, target: "destination:#{id}")
      end

      def self.rotate(id : Int64, access : String, secret : String, host_key : String, actor : Audit::Actor) : Nil
        raise ValidationError.new("Enter the new credentials.") if id == 0 || (secret.empty? && host_key.empty?)
        target = resolve(id)
        config = if s3 = target.s3
                   raise ValidationError.new("Enter both keys.") if access.empty? || secret.empty?
                   s3.copy_with(access_key: access, secret_key: secret)
                 else
                   ssh = target.ssh
                   updated = ssh.copy_with(private_key: secret.gsub("\r\n", "\n").presence || ssh.private_key, host_key: host_key.presence || ssh.host_key)
                   SftpClient.validate(updated)
                   updated
                 end
        Hotdish.db.writer.exec("UPDATE backup_destinations SET config = ? WHERE id = ?", Hotdish.secret_box.encrypt(config.to_json), id)
        Audit.record("backup.destination_credentials", actor, target: "destination:#{id}")
        Remote::Controller.push_config_all
      end

      def self.tune(id : Int64, options : HostTypes::TransferOptions, actor : Audit::Actor) : Nil
        target = resolve(id)
        maximum = target.s3 ? 8 : 256
        raise ValidationError.new("Choose between 1 and #{maximum} concurrent requests.") unless options.concurrency.in?(1..maximum)
        raise ValidationError.new("Choose a part size of 8, 16, 32 or 64 MiB.") unless {8, 16, 32, 64}.includes?(options.part_mib)
        unless options.upload_kib.in?(0..100_000_000) && options.download_kib.in?(0..100_000_000)
          raise ValidationError.new("Enter rates from 0 to 100000000 KiB/s.")
        end
        default = target.s3 ? 1 : 64
        options = options.copy_with(concurrency: 0) if options.concurrency == default
        Hotdish.db.writer.exec("UPDATE backup_destinations SET transfer = ? WHERE id = ?", options.to_json, id)
        Audit.record("backup.transfer_settings", actor, target: "destination:#{id}", details: options)
        Remote::Controller.push_config_all
      end

      def self.resolve(id : Int64, host_id : Int64? = nil) : Target
        name, kind, sealed, options = Hotdish.db.reader.query_one?("SELECT name, kind, config, transfer FROM backup_destinations WHERE id = ?", id, as: {String, String, String?, String}) || raise Unavailable.new("no such backup destination")
        transfer = HostTypes::TransferOptions.from_json(options)
        if id == 0
          s3 = host_id ? S3Targets.for_host(host_id) : S3.target?
          return Target.legacy(s3 || raise Unavailable.new("S3 isn't set up yet")).copy_with(transfer: transfer)
        end
        raw = Hotdish.secret_box.decrypt(sealed || raise Unavailable.new("missing credentials"))
        kind == "s3" ? Target.new(id, name, HostTypes::S3Target.from_json(raw), transfer: transfer) : Target.new(id, name, sftp: HostTypes::SftpTarget.from_json(raw), transfer: transfer)
      rescue SecretBox::Error
        raise Unavailable.new("can't decrypt the credentials for backup destination #{id}")
      end

      def self.for_vm(vm_id : Int64, host_id : Int64) : Array(Target)
        ids = selected(vm_id)
        raise Unavailable.new("no backup destination is set up. Add one under Settings, Integrations first") if ids.empty?
        ids.map { |id| resolve(id, host_id) }
      end

      def self.prefix(targets : Array(Target)) : String
        targets.find(&.id.zero?).try(&.prefix) || ""
      end

      def self.check_host(host : Host, targets : Array(Target)) : Nil
        if targets.any? { |target| !target.legacy? } && !host.supports?(FEATURE)
          raise Unavailable.new("update #{host.name} first to use these backup settings")
        end
      end

      def self.test(id : Int64, actor : Audit::Actor) : Nil
        target = resolve(id)
        client = Storage.new(target)
        key = "_hotdish/test-#{Random::Secure.hex(12)}"
        body = Random::Secure.hex(32)
        client.put(key, body)
        begin
          raise Error.new("the test file didn't match") unless client.get(key) == body
        ensure
          client.delete(key)
        end
        Audit.record("backup.destination_test", actor, target: "destination:#{id}")
      end
    end
  end
end
