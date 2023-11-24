require "crypto/bcrypt/password"
require "./errors"
require "./sessions"

module Hotdish
  module Auth
    MIN_PASSWORD_LENGTH = 10
    MAX_PASSWORD_BYTES  = 72
    USERNAME_PATTERN    = /\A[a-z0-9][a-z0-9._-]{1,63}\z/

    record User, id : Int64, username : String, password_hash : String, totp_secret : String?, totp_enabled : Bool, totp_last_step : Int64, created_at : Int64

    @@bcrypt_cost : Int32 = 12
    @@dummy_hash : String? = nil
    @@dummy_cost : Int32 = 0

    def self.bcrypt_cost : Int32
      @@bcrypt_cost
    end

    def self.bcrypt_cost=(cost : Int32) : Int32
      @@bcrypt_cost = cost
    end

    def self.normalize_username(username : String) : String
      username.strip.downcase
    end

    def self.validate_password!(password : String) : Nil
      raise ValidationError.new("password must be at least #{MIN_PASSWORD_LENGTH} characters") if password.size < MIN_PASSWORD_LENGTH
      raise ValidationError.new("password can't be longer than #{MAX_PASSWORD_BYTES} bytes") if password.bytesize > MAX_PASSWORD_BYTES
    end

    def self.hash_password(password : String) : String
      Crypto::Bcrypt::Password.create(password, cost: @@bcrypt_cost).to_s
    end

    USER_COLUMNS = "id, username, password_hash, totp_secret, totp_enabled, totp_last_step, created_at"

    def self.read_user(rs : DB::ResultSet) : User
      User.new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String?), rs.read(Int64) == 1, rs.read(Int64), rs.read(Int64))
    end

    def self.find_user(username : String) : User?
      Hotdish.db.reader.query_one?("SELECT #{USER_COLUMNS} FROM users WHERE username = ?", normalize_username(username)) { |row| read_user(row) }
    end

    def self.find_user(id : Int64) : User?
      Hotdish.db.reader.query_one?("SELECT #{USER_COLUMNS} FROM users WHERE id = ?", id) { |row| read_user(row) }
    end

    def self.user_count : Int64
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM users", as: Int64)
    end

    def self.create_user(username : String, password : String) : Int64
      name = normalize_username(username)
      raise ValidationError.new("usernames are 2 to 64 characters: letters, numbers, dots, dashes or underscores") unless name.matches?(USERNAME_PATTERN)
      validate_password!(password)
      raise ValidationError.new("username is already taken") if find_user(name)
      Hotdish.db.writer.exec("INSERT INTO users (username, password_hash) VALUES (?, ?)", name, hash_password(password)).last_insert_id
    end

    def self.setup_needed? : Bool
      user_count == 0
    end

    def self.create_first_user(username : String, password : String) : Int64
      name = normalize_username(username)
      raise ValidationError.new("usernames are 2 to 64 characters: letters, numbers, dots, dashes or underscores") unless name.matches?(USERNAME_PATTERN)
      validate_password!(password)
      digest = hash_password(password)
      Hotdish.db.transaction do |conn|
        raise SetupClosedError.new("this panel already has an account") if conn.query_one("SELECT COUNT(*) FROM users", as: Int64) > 0
        conn.exec("INSERT INTO users (username, password_hash) VALUES (?, ?)", name, digest).last_insert_id
      end
    end

    def self.set_password(username : String, password : String, keep_session_id : Int64? = nil) : Nil
      user = find_user(username) || raise Error.new("no user with that username")
      validate_password!(password)
      Hotdish.db.writer.exec("UPDATE users SET password_hash = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", hash_password(password), user.id)
      Sessions.destroy_for_user(user.id, except: keep_session_id)
    end

    def self.password_matches?(user : User, password : String) : Bool
      return false if password.empty? || password.bytesize > MAX_PASSWORD_BYTES
      Crypto::Bcrypt::Password.new(user.password_hash).verify(password)
    rescue Crypto::Bcrypt::Error | ArgumentError
      false
    end

    def self.authenticate(username : String, password : String) : User?
      user = find_user(username)
      unless user
        burn_time(password)
        return
      end
      password_matches?(user, password) ? user : nil
    end

    private def self.burn_time(password : String) : Nil
      if @@dummy_hash.nil? || @@dummy_cost != @@bcrypt_cost
        @@dummy_hash = hash_password("hotdish-timing-equalizer")
        @@dummy_cost = @@bcrypt_cost
      end
      Crypto::Bcrypt::Password.new(@@dummy_hash.as(String)).verify(password.byte_slice(0, MAX_PASSWORD_BYTES).scrub)
    rescue Crypto::Bcrypt::Error | ArgumentError
      nil
    end
  end
end
