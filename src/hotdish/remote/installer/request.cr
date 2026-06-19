require "../remote"
require "../enrollment"

module Hotdish
  module Remote
    class Installer
      class ValidationError < Remote::Error
      end

      class Failure < Remote::Error
      end

      record Request,
        address : String,
        port : Int32,
        username : String,
        password : String?,
        private_key : String?,
        name : String?,
        bridge : String?,
        create_bridge : Bool = false,
        tailscale : Bool = true do
        HOSTNAME  = /\A[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?\z/
        IPV6      = /\A[0-9A-Fa-f:.]{2,45}\z/
        USERNAME  = /\A[A-Za-z_][A-Za-z0-9_.-]{0,31}\z/
        BRIDGE    = /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,14}\z/
        MAX_KEY   = 16_384
        MAX_PASS  =  1_024
        KEY_START = /\A-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\n/
        KEY_END   = /\n-----END [A-Z0-9 ]*PRIVATE KEY-----\n\z/

        def self.from_fields(fields : Hash(String, String | Array(String))) : Request
          address = field(fields, "address").strip.lstrip('[').rstrip(']')
          raise ValidationError.new("enter the host's IP address or name") if address.empty?
          unless address.matches?(HOSTNAME) || (address.includes?(':') && address.matches?(IPV6))
            raise ValidationError.new("#{address.size > 60 ? "that" : address} doesn't look like an IP address or a hostname")
          end
          port_text = field(fields, "port").strip
          port = port_text.empty? ? 22 : (port_text.to_i? || 0)
          raise ValidationError.new("the SSH port is a number from 1 to 65535") unless 1 <= port <= 65535
          username = field(fields, "username").strip
          raise ValidationError.new("enter the username you log in to the host with") if username.empty?
          raise ValidationError.new("that username has characters a Linux username can't have") unless username.matches?(USERNAME)
          password = field(fields, "password")
          key = field(fields, "private_key").strip
          raise ValidationError.new("use a password or a private key, not both") if !password.empty? && !key.empty?
          raise ValidationError.new("enter the password for #{username}, or paste a private key") if password.empty? && key.empty?
          if password.empty?
            normalized = normalize_key(key)
            name = optional_name(fields)
            return new(address, port, username, nil, normalized, name, optional_bridge(fields), flag(fields, "create_bridge"), wants_tailscale?(fields))
          end
          raise ValidationError.new("that password is too long") if password.bytesize > MAX_PASS
          raise ValidationError.new("the password can't have line breaks in it") if password.includes?('\n') || password.includes?('\r') || password.includes?('\0')
          new(address, port, username, password, nil, optional_name(fields), optional_bridge(fields), flag(fields, "create_bridge"), wants_tailscale?(fields))
        end

        def self.normalize_key(text : String) : String
          raise ValidationError.new("that private key is too big") if text.bytesize > MAX_KEY
          key = text.gsub("\r\n", "\n").gsub('\r', '\n').strip + "\n"
          unless key.matches?(KEY_START) && key.matches?(KEY_END)
            raise ValidationError.new("that doesn't look like a private key. Paste the whole file, BEGIN and END lines included")
          end
          raise ValidationError.new("that key has a passphrase, and the panel can't ask for it. Use a key without one, or log in with the password") if key.includes?("ENCRYPTED")
          raise ValidationError.new("the key has a null byte in it") if key.includes?('\0')
          key
        end

        def self.optional_name(fields : Hash(String, String | Array(String))) : String?
          name = field(fields, "name").strip
          return nil if name.empty?
          raise ValidationError.new("host names are letters, numbers, dots, dashes and underscores") unless name.matches?(Enrollment::NAME_FORMAT)
          name
        end

        def self.optional_bridge(fields : Hash(String, String | Array(String))) : String?
          bridge = field(fields, "bridge").strip
          return nil if bridge.empty?
          raise ValidationError.new("bridge names are letters, numbers, dots, dashes and underscores, like br0") unless bridge.matches?(BRIDGE)
          bridge
        end

        def self.flag(fields : Hash(String, String | Array(String)), key : String) : Bool
          field(fields, key).strip.downcase.in?("1", "on", "true", "yes")
        end

        def self.wants_tailscale?(fields : Hash(String, String | Array(String))) : Bool
          field(fields, "tailscale").strip.downcase != "no"
        end

        def self.field(fields : Hash(String, String | Array(String)), key : String) : String
          value = fields[key]?
          value.is_a?(String) ? value : ""
        end

        def password? : Bool
          !password.nil?
        end

        def to_params : Hash(String, String)
          {
            "address"       => address,
            "port"          => port.to_s,
            "username"      => username,
            "auth"          => password? ? "password" : "key",
            "name"          => name || "",
            "bridge"        => bridge || "",
            "create_bridge" => create_bridge.to_s,
            "tailscale"     => tailscale.to_s,
          }
        end
      end
    end
  end
end
