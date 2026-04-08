require "digest/sha1"
require "random/secure"
require "crypto/subtle"
require "uri"
require "./base32"

module Hotdish
  module Auth
    module TOTP
      STEP_SECONDS   = 30
      DIGITS         =  6
      SECRET_BYTES   = 20
      BLOCK_SIZE     = 64
      DEFAULT_ISSUER = "Hot Dish"

      def self.generate_secret : String
        Base32.encode(Random::Secure.random_bytes(SECRET_BYTES))
      end

      def self.hmac_sha1(key : Bytes, message : Bytes) : Bytes
        key = Digest::SHA1.digest(key) if key.size > BLOCK_SIZE
        padded = Bytes.new(BLOCK_SIZE, 0_u8)
        key.copy_to(padded)
        inner = IO::Memory.new
        outer = IO::Memory.new
        BLOCK_SIZE.times do |index|
          inner.write_byte(padded[index] ^ 0x36_u8)
          outer.write_byte(padded[index] ^ 0x5c_u8)
        end
        inner.write(message)
        outer.write(Digest::SHA1.digest(inner.to_slice))
        Digest::SHA1.digest(outer.to_slice)
      end

      def self.hotp(secret : Bytes, counter : Int64, digits : Int32 = DIGITS) : String
        message = Bytes.new(8)
        8.times { |index| message[7 - index] = ((counter >> (8 * index)) & 0xff).to_u8 }
        mac = hmac_sha1(secret, message)
        offset = (mac[19] & 0x0f).to_i
        binary = ((mac[offset] & 0x7f).to_u32 << 24) | (mac[offset + 1].to_u32 << 16) | (mac[offset + 2].to_u32 << 8) | mac[offset + 3].to_u32
        (binary % (10_u32 ** digits)).to_s.rjust(digits, '0')
      end

      def self.step_for(time : Time) : Int64
        time.to_unix // STEP_SECONDS
      end

      def self.code_at(secret : String, time : Time = Time.utc, digits : Int32 = DIGITS) : String
        hotp(Base32.decode(secret), step_for(time), digits)
      end

      def self.verify(secret : String, code : String, now : Time = Time.utc, window : Int32 = 1, after_step : Int64 = 0_i64) : Int64?
        candidate = code.gsub(/\s/, "")
        return unless candidate.size == DIGITS && candidate.each_char.all?(&.ascii_number?)
        key = Base32.decode(secret)
        current = step_for(now)
        matched : Int64? = nil
        (-window..window).each do |offset|
          step = current + offset
          next if step <= after_step || step < 0
          expected = hotp(key, step)
          matched = step if Crypto::Subtle.constant_time_compare(expected, candidate)
        end
        matched
      end

      def self.otpauth_uri(secret : String, account : String, issuer : String = DEFAULT_ISSUER) : String
        label = URI.encode_path_segment("#{issuer}:#{account}")
        "otpauth://totp/#{label}?secret=#{secret}&issuer=#{URI.encode_path_segment(issuer)}"
      end
    end
  end
end
