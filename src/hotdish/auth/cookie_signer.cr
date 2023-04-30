require "openssl/hmac"
require "random/secure"
require "crypto/subtle"

module Hotdish
  module Auth
    module CookieSigner
      KEY_NAME = "auth.cookie_key"

      @@key : Bytes? = nil
      @@mutex = Mutex.new

      def self.key : Bytes
        @@mutex.synchronize do
          cached = @@key
          return cached if cached
          stored = Settings.secret(KEY_NAME)
          if stored.nil? || stored.empty?
            stored = Random::Secure.hex(32)
            Settings.set_secret(KEY_NAME, stored)
          end
          @@key = stored.hexbytes
        end
      end

      def self.reset_cache : Nil
        @@mutex.synchronize { @@key = nil }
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
    end
  end
end
