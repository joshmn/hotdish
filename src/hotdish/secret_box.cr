require "openssl"
require "openssl/hmac"
require "base64"
require "random/secure"
require "crypto/subtle"

module Hotdish
  class SecretBox
    class Error < Exception
    end

    PREFIX = "v1:"

    @enc_key : Bytes
    @mac_key : Bytes

    def initialize(master : Bytes)
      raise Error.new("the secret key must be 32 bytes") unless master.size == 32
      @enc_key = OpenSSL::HMAC.digest(:sha256, master, "hotdish-enc")
      @mac_key = OpenSSL::HMAC.digest(:sha256, master, "hotdish-mac")
    end

    def self.load(path : String = Paths.secret_key) : SecretBox
      new(read_key(path))
    end

    def self.read_key(path : String) : Bytes
      text = File.read(path).strip
      raise Error.new("the secret key at #{path} must be 64 hex characters") unless text.size == 64
      text.hexbytes
    end

    def self.generate_key(path : String) : Nil
      return if File.exists?(path)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, Random::Secure.hex(32) + "\n", perm: 0o600)
    end

    def encrypt(plaintext : String) : String
      iv = Random::Secure.random_bytes(16)
      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.encrypt
      cipher.key = @enc_key
      cipher.iv = iv
      body = IO::Memory.new
      body.write(cipher.update(plaintext.to_slice))
      body.write(cipher.final)
      payload = iv + body.to_slice
      tag = OpenSSL::HMAC.digest(:sha256, @mac_key, payload)
      PREFIX + Base64.strict_encode(payload + tag)
    end

    def decrypt(encoded : String) : String
      raise Error.new("unknown secret format, expected the v1: prefix") unless encoded.starts_with?(PREFIX)
      raw = Base64.decode(encoded.lchop(PREFIX))
      raise Error.new("the stored secret is too short to be real") if raw.size < 16 + 32
      payload = raw[0, raw.size - 32]
      tag = raw[raw.size - 32, 32]
      expected = OpenSSL::HMAC.digest(:sha256, @mac_key, payload)
      raise Error.new("couldn't decrypt the secret, the secret key is wrong or the stored value is damaged") unless Crypto::Subtle.constant_time_compare(tag, expected)
      cipher = OpenSSL::Cipher.new("aes-256-cbc")
      cipher.decrypt
      cipher.key = @enc_key
      cipher.iv = payload[0, 16]
      plain = IO::Memory.new
      plain.write(cipher.update(payload[16, payload.size - 16]))
      plain.write(cipher.final)
      String.new(plain.to_slice)
    end
  end

  def self.secret_box : SecretBox
    application.secret_box
  end

  def self.secret_box? : SecretBox?
    application.secret_box?
  end

  def self.secret_box=(value : SecretBox?) : SecretBox?
    application.secret_box = value
  end
end
