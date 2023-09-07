require "./backups"

module Hotdish
  module Backups
    module Mac
      def self.random : String
        bytes = Random::Secure.random_bytes(3)
        "52:54:00:#{bytes.map { |byte| byte.to_s(16).rjust(2, '0') }.join(':')}"
      end
    end
  end
end
