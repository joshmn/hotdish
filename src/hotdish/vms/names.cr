module Hotdish
  module VMs
    module Names
      PATTERN = /\A[a-z][a-z0-9-]{0,62}\z/
      LIMIT   = 63
      RULES   = "VM names start with a lowercase letter, use only lowercase letters, numbers and hyphens, and run up to 63 characters"

      def self.valid?(name : String) : Bool
        name.matches?(PATTERN)
      end
    end
  end
end
