require "openssl"

class OpenSSL::SSL::Context
  def add_x509_verify_flags(flags : OpenSSL::SSL::X509VerifyFlags)
    param = LibSSL.ssl_ctx_get0_param(to_unsafe)
    result = LibCrypto.x509_verify_param_set_flags(param, flags)
    raise OpenSSL::Error.new("X509_VERIFY_PARAM_set_flags") unless result == 1
  end
end
