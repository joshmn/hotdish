require "../../files"
require "../remote"
require "../pki"
require "./link"

module Hotdish
  module Remote
    module Agent
      module Renewer
        CHECK_EVERY = 24 * 3600

        def self.due?(certificate_path : String = Files.certificate, now : Time = Time.utc) : Bool
          not_before, not_after = PKI.validity(certificate_path)
          PKI.renewal_due?(not_before, not_after, now)
        end

        def self.renew(ask : Proc(String, String), force : Bool = false) : Bool
          return false unless force || due?
          csr = PKI.generate_csr(Files.key, "hotdish-agent")
          certificate = ask.call(csr)
          staged = "#{Files.certificate}.new"
          begin
            File.write(staged, certificate, perm: 0o600)
            raise Error.new("the renewed certificate doesn't chain to the CA") unless PKI.verify(staged, Files.ca)
            raise Error.new("the renewed certificate doesn't match this agent's key") unless PKI.key_matches?(staged, Files.key)
            File.rename(staged, Files.certificate)
          ensure
            Hotdish.delete_file?(staged)
          end
          Log.info { "renewed the agent certificate" }
          true
        end
      end
    end
  end
end
