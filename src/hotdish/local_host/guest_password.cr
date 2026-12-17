module Hotdish
  class LocalHost < Host
    class GuestPassword
      def initialize(@host : LocalHost)
      end

      def set_user_password(name : String, user : String, password_hash : String?) : Nil
        raise Error.new("#{user} isn't a valid username") unless CloudInit::USERNAME_PATTERN.matches?(user)
        if hash = password_hash
          raise Error.new("that password hash isn't in crypt format") unless CloudInit::PASSWORD_HASH_PATTERN.matches?(hash)
          @host.agent.set_user_password(name, user, hash)
        else
          result = @host.agent.exec(name, ["usermod", "-p", "!", user], timeout: 30.seconds)
          return if result.success?
          raise Error.new("couldn't lock the password for #{user} on #{name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
        end
      end
    end
  end
end
