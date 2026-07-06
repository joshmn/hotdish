require "digest/sha512"
require "random/secure"
require "./errors"

module Hotdish
  module VMs
    module Password
      ALPHABET        = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
      GENERATED_CHARS = "abcdefghijkmnpqrstuvwxyz23456789"
      GENERATED_GROUP =           5
      GENERATED_PARTS =           4
      MIN_LENGTH      =           8
      MAX_LENGTH      =         128
      DEFAULT_ROUNDS  =        5000
      MIN_ROUNDS      =        1000
      MAX_ROUNDS      = 999_999_999
      SALT_LENGTH     =          16
      ROUNDS          =     100_000

      HASH_PATTERNS = [
        /\A\$6\$(?:rounds=[0-9]{1,9}\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}\z/,
        /\A\$5\$(?:rounds=[0-9]{1,9}\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{43}\z/,
        /\A\$y\$[.\/0-9A-Za-z]{1,32}\$[.\/0-9A-Za-z]{1,86}\$[.\/0-9A-Za-z]{43}\z/,
      ]

      ORDER = [
        {0, 21, 42}, {22, 43, 1}, {44, 2, 23}, {3, 24, 45}, {25, 46, 4}, {47, 5, 26}, {6, 27, 48},
        {28, 49, 7}, {50, 8, 29}, {9, 30, 51}, {31, 52, 10}, {53, 11, 32}, {12, 33, 54}, {34, 55, 13},
        {56, 14, 35}, {15, 36, 57}, {37, 58, 16}, {59, 17, 38}, {18, 39, 60}, {40, 61, 19}, {62, 20, 41},
      ]

      class_property rounds : Int32 = ROUNDS

      def self.hash(password : String) : String
        validate!(password)
        sha512_crypt(password, salt, rounds)
      end

      def self.generate : String
        Array.new(GENERATED_PARTS) do
          String.build do |io|
            GENERATED_GROUP.times { io << GENERATED_CHARS[Random::Secure.rand(GENERATED_CHARS.size)] }
          end
        end.join('-')
      end

      def self.salt : String
        String.build do |io|
          SALT_LENGTH.times { io << ALPHABET[Random::Secure.rand(ALPHABET.size)] }
        end
      end

      def self.validate!(password : String) : Nil
        raise ValidationError.new("type a password") if password.empty?
        raise ValidationError.new("the password needs at least #{MIN_LENGTH} characters") if password.size < MIN_LENGTH
        raise ValidationError.new("the password can't be longer than #{MAX_LENGTH} characters") if password.size > MAX_LENGTH
        raise ValidationError.new("the password has characters that can't be typed, like a line break") if password.each_char.any?(&.control?)
        raise ValidationError.new("the password isn't valid UTF-8 text") unless password.valid_encoding?
      end

      def self.hash_like?(text : String) : Bool
        HASH_PATTERNS.any?(&.matches?(text))
      end

      def self.check_hash!(text : String) : String
        hash = text.strip
        return hash if hash_like?(hash)
        raise ValidationError.new("password_hash must be a crypt hash that starts with $6$, $5$ or $y$, like the output of mkpasswd -m sha-512")
      end

      def self.crypt(password : String, setting : String) : String
        raise ValidationError.new("only $6$ hashes can be made here") unless setting.starts_with?("$6$")
        rest = setting[3..]
        custom = nil
        if rest.starts_with?("rounds=")
          digits, separator, after = rest[7..].partition('$')
          raise ValidationError.new("the rounds in #{setting} aren't a number") if separator.empty? || digits.to_i64?.nil?
          custom = digits.to_i64.clamp(MIN_ROUNDS.to_i64, MAX_ROUNDS.to_i64).to_i32
          rest = after
        end
        sha512_crypt(password, rest.partition('$')[0], custom)
      end

      def self.sha512_crypt(password : String, salt : String, rounds : Int32? = nil) : String
        cut = salt.byte_slice(0, SALT_LENGTH)
        count = rounds.try(&.clamp(MIN_ROUNDS, MAX_ROUNDS)) || DEFAULT_ROUNDS
        result = sha512_rounds(password.to_slice, cut.to_slice, count)
        String.build do |io|
          io << "$6$"
          io << "rounds=" << count << '$' if rounds
          io << cut << '$'
          encode(io, result)
        end
      end

      private def self.sha512_rounds(key : Bytes, salt : Bytes, rounds : Int32) : Bytes
        alternate = digest { |sha| sha.update(key); sha.update(salt); sha.update(key) }
        intermediate = digest do |sha|
          sha.update(key)
          sha.update(salt)
          remaining = key.size
          while remaining > 64
            sha.update(alternate)
            remaining -= 64
          end
          sha.update(alternate[0, remaining])
          bits = key.size
          while bits > 0
            sha.update((bits & 1) != 0 ? alternate : key)
            bits >>= 1
          end
        end
        key_digest = digest { |sha| key.size.times { sha.update(key) } }
        key_sequence = Bytes.new(key.size) { |index| key_digest[index % 64] }
        salt_digest = digest { |sha| (16 + intermediate[0].to_i).times { sha.update(salt) } }
        salt_sequence = salt_digest[0, salt.size]
        current = intermediate
        rounds.times do |round|
          previous = current
          current = digest do |sha|
            sha.update(round.odd? ? key_sequence : previous)
            sha.update(salt_sequence) unless round % 3 == 0
            sha.update(key_sequence) unless round % 7 == 0
            sha.update(round.odd? ? previous : key_sequence)
          end
        end
        current
      end

      private def self.digest(& : Digest::SHA512 ->) : Bytes
        sha = Digest::SHA512.new
        yield sha
        sha.final
      end

      private def self.encode(io : IO, bytes : Bytes) : Nil
        ORDER.each { |(high, middle, low)| encode_group(io, bytes[high], bytes[middle], bytes[low], 4) }
        encode_group(io, 0_u8, 0_u8, bytes[63], 2)
      end

      private def self.encode_group(io : IO, high : UInt8, middle : UInt8, low : UInt8, count : Int32) : Nil
        word = (high.to_u32 << 16) | (middle.to_u32 << 8) | low.to_u32
        count.times do
          io << ALPHABET[word & 0x3f]
          word >>= 6
        end
      end
    end
  end
end
