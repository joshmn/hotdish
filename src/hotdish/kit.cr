require "openssl"
require "openssl/hmac"
require "openssl/pkcs5"
require "random/secure"
require "crypto/subtle"

module Hotdish
  module Kit
    class Error < Exception
    end

    class WrongPassphrase < Error
    end

    MAGIC      = "HDKIT1".to_slice
    SALT_SIZE  =      16
    IV_SIZE    =      16
    TAG_SIZE   =      32
    ITERATIONS = 600_000

    def self.seal(data : Bytes, passphrase : String) : Bytes
      raise Error.new("a passphrase is required") if passphrase.empty?
      salt = Random::Secure.random_bytes(SALT_SIZE)
      iv = Random::Secure.random_bytes(IV_SIZE)
      enc_key, mac_key = derive(passphrase, salt)

      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.encrypt
      cipher.key = enc_key
      cipher.iv = iv
      body = IO::Memory.new
      body.write(cipher.update(data))
      body.write(cipher.final)

      buffer = IO::Memory.new
      buffer.write(MAGIC)
      buffer.write(salt)
      buffer.write(iv)
      buffer.write(body.to_slice)
      buffer.write(OpenSSL::HMAC.digest(:sha256, mac_key, buffer.to_slice))
      buffer.to_slice
    end

    def self.open(data : Bytes, passphrase : String) : Bytes
      minimum = MAGIC.size + SALT_SIZE + IV_SIZE + TAG_SIZE
      raise Error.new("that isn't a Hot Dish recovery kit") if data.size < minimum || data[0, MAGIC.size] != MAGIC
      salt = data[MAGIC.size, SALT_SIZE]
      iv = data[MAGIC.size + SALT_SIZE, IV_SIZE]
      payload = data[0, data.size - TAG_SIZE]
      tag = data[data.size - TAG_SIZE, TAG_SIZE]
      enc_key, mac_key = derive(passphrase, salt)

      expected = OpenSSL::HMAC.digest(:sha256, mac_key, payload)
      raise WrongPassphrase.new("wrong passphrase, or the file is damaged") unless Crypto::Subtle.constant_time_compare(tag, expected)

      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.decrypt
      cipher.key = enc_key
      cipher.iv = iv
      plain = IO::Memory.new
      plain.write(cipher.update(payload[MAGIC.size + SALT_SIZE + IV_SIZE, payload.size - MAGIC.size - SALT_SIZE - IV_SIZE]))
      plain.write(cipher.final)
      plain.to_slice
    end

    private def self.derive(passphrase : String, salt : Bytes) : {Bytes, Bytes}
      material = OpenSSL::PKCS5.pbkdf2_hmac(passphrase, salt, ITERATIONS, OpenSSL::Algorithm::SHA256, 64)
      {material[0, 32], material[32, 32]}
    end
  end
end
