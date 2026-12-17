module Hotdish
  module Remote
    module Join
      class Token
        def full_token(token : String) : String
          "#{token}.#{PKI.ca_fingerprint}"
        end

        def digest(token : String) : String?
          return nil unless token.matches?(TOKEN_FORMAT)
          Enrollment.hash(full_token(token))
        end
      end
    end
  end
end
