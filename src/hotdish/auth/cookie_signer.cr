require "openssl/hmac"
require "random/secure"
require "crypto/subtle"

module Hotdish
  module Auth
    module CookieSigner
      KEY_NAME = "auth.cookie_key"

      def self.key : Bytes
        stored = read_key
        unless stored
          Hotdish.db.writer.exec("INSERT OR IGNORE INTO settings (key, value, encrypted) VALUES (?, ?, 1)", KEY_NAME, Hotdish.secret_box.encrypt(Random::Secure.hex(32)))
          stored = read_key
        end
        Hotdish.secret_box.decrypt(stored.as(String)).hexbytes
      end

      def self.sign(value : String) : String
        "#{value}.#{signature(value)}"
      end

      def self.verify(signed : String) : String?
        separator = signed.rindex('.')
        return unless separator
        value = signed[0, separator]
        supplied = signed[separator + 1..]
        Crypto::Subtle.constant_time_compare(signature(value), supplied) ? value : nil
      end

      private def self.signature(value : String) : String
        OpenSSL::HMAC.hexdigest(:sha256, key, value)
      end

      private def self.read_key : String?
        Hotdish.db.reader.query_one?("SELECT value FROM settings WHERE key = ? AND encrypted = 1", KEY_NAME, as: String)
      end
    end
  end
end
