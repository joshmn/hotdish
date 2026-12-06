require "json"
require "base64"
require "./kit"
require "./secret_box"

module Hotdish
  module Keys
    class Error < Exception
    end

    SSH_KEY_NAME = "hotdish_ed25519"
    AGE_KEY_NAME = "backup.age.key"

    def self.ensure! : Nil
      SecretBox.generate_key(Paths.secret_key)
      Dir.mkdir_p(Paths.keys, 0o700)
      if !File.exists?(ssh_private_key_path)
        generate_ssh_key
      elsif !File.exists?(ssh_public_key_path)
        restore_ssh_public_key
      end
      generate_age_key unless File.exists?(age_identity_path)
      [ssh_private_key_path, ssh_public_key_path, age_identity_path].each { |path| File.chmod(path, 0o600) }
      File.write(known_hosts_path, "", perm: 0o600) unless File.exists?(known_hosts_path)
    end

    def self.ssh_private_key_path : String
      File.join(Paths.keys, SSH_KEY_NAME)
    end

    def self.ssh_public_key_path : String
      ssh_private_key_path + ".pub"
    end

    def self.known_hosts_path : String
      File.join(Paths.keys, "known_hosts")
    end

    def self.age_identity_path : String
      File.join(Paths.keys, AGE_KEY_NAME)
    end

    def self.ssh_public_key : String
      read(ssh_public_key_path).strip
    end

    def self.age_identity : String
      read(age_identity_path)
    end

    def self.age_recipient : String
      line = age_identity.each_line.find(&.starts_with?("# public key:"))
      recipient = line.try(&.split(':', 2)[1]?.try(&.strip))
      return recipient if recipient && !recipient.empty?
      result = Shell.run!("age-keygen", ["-y", age_identity_path])
      result.stdout.strip
    end

    def self.reset_age_key : String?
      Dir.mkdir_p(Paths.keys, 0o700)
      retired = nil
      if File.exists?(age_identity_path)
        path = retired_age_key_path
        File.rename(age_identity_path, path)
        retired = path
      end
      begin
        generate_age_key
      rescue error
        if retired
          File.delete?(age_identity_path)
          File.rename(retired, age_identity_path)
        end
        raise error
      end
      File.chmod(age_identity_path, 0o600)
      retired
    end

    private def self.retired_age_key_path : String
      base = "#{age_identity_path}.retired-#{Time.utc.to_s("%Y%m%d%H%M%S")}"
      path = base
      count = 1
      while File.exists?(path)
        count += 1
        path = "#{base}-#{count}"
      end
      path
    end

    def self.recovery_kit(passphrase : String) : Bytes
      payload = {
        "version"         => 1,
        "created_at"      => Time.utc.to_unix,
        "secret_key"      => read(Paths.secret_key).strip,
        "age_identity"    => age_identity,
        "ssh_private_key" => read(ssh_private_key_path),
        "ssh_public_key"  => ssh_public_key,
      } of String => String | Int32 | Int64
      PANEL_IDENTITY.each do |field, name|
        path = File.join(Paths.keys, name)
        payload[field] = File.read(path) if File.file?(path)
      end
      Kit.seal(payload.to_json.to_slice, passphrase)
    end

    PANEL_IDENTITY = {
      "panel_ca"          => "ca.pem",
      "panel_ca_key"      => "ca.key",
      "panel_server_cert" => "server.pem",
      "panel_server_key"  => "server.key",
    }

    private def self.read(path : String) : String
      raise Error.new("#{path} doesn't exist yet, run hotdish setup first") unless File.exists?(path)
      File.read(path)
    end

    private def self.generate_ssh_key : Nil
      File.delete?(ssh_private_key_path)
      File.delete?(ssh_public_key_path)
      Shell.run!("ssh-keygen", ["-t", "ed25519", "-N", "", "-C", "hotdish", "-f", ssh_private_key_path])
      raise Error.new("ssh-keygen didn't write #{ssh_private_key_path}") unless File.exists?(ssh_private_key_path) && File.exists?(ssh_public_key_path)
    end

    private def self.restore_ssh_public_key : Nil
      result = Shell.run!("ssh-keygen", ["-y", "-f", ssh_private_key_path])
      text = result.stdout.strip
      raise Error.new("ssh-keygen couldn't read the public key from #{ssh_private_key_path}") unless text.starts_with?("ssh-")
      File.write(ssh_public_key_path, "#{text}\n", perm: 0o600)
    end

    private def self.generate_age_key : Nil
      Shell.run!("age-keygen", ["-o", age_identity_path])
      raise Error.new("age-keygen didn't write #{age_identity_path}") unless File.exists?(age_identity_path)
    end
  end
end
