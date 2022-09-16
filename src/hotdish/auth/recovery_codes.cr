require "crypto/bcrypt/password"
require "random/secure"
require "./errors"

module Hotdish
  module Auth
    module RecoveryCodes
      COUNT   = 10
      PATTERN = /\A[0-9a-f]{10}\z/

      @@cost : Int32 = 10

      def self.cost : Int32
        @@cost
      end

      def self.cost=(value : Int32) : Int32
        @@cost = value
      end

      def self.normalize(input : String) : String
        input.downcase.gsub(/[\s-]/, "")
      end

      def self.format(code : String) : String
        "#{code[0, 5]}-#{code[5, 5]}"
      end

      def self.looks_like_code?(input : String) : Bool
        normalize(input).matches?(PATTERN)
      end

      def self.generate(user_id : Int64) : Array(String)
        codes = Array.new(COUNT) { Random::Secure.hex(5) }
        hashes = codes.map { |code| Crypto::Bcrypt::Password.create(code, cost: @@cost).to_s }
        Hotdish.db.transaction do |conn|
          conn.exec("DELETE FROM recovery_codes WHERE user_id = ?", user_id)
          hashes.each { |hash| conn.exec("INSERT INTO recovery_codes (user_id, code_hash) VALUES (?, ?)", user_id, hash) }
        end
        codes.map { |code| format(code) }
      end

      def self.remaining(user_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM recovery_codes WHERE user_id = ? AND used_at IS NULL", user_id, as: Int64)
      end

      def self.consume(user_id : Int64, input : String) : Bool
        code = normalize(input)
        return false unless code.matches?(PATTERN)
        rows = Hotdish.db.reader.query_all("SELECT id, code_hash FROM recovery_codes WHERE user_id = ? AND used_at IS NULL", user_id) { |row| {row.read(Int64), row.read(String)} }
        matched : Int64? = nil
        rows.each do |(id, hash)|
          matched = id if Crypto::Bcrypt::Password.new(hash).verify(code)
        end
        return false unless matched
        result = Hotdish.db.writer.exec("UPDATE recovery_codes SET used_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND used_at IS NULL", matched)
        result.rows_affected == 1
      end
    end
  end
end
