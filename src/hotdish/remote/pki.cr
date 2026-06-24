require "base64"
require "digest/sha256"
require "file_utils"
require "./remote"

module Hotdish
  module Remote
    module PKI
      CA_KEY      = "ca.key"
      CA_CERT     = "ca.pem"
      SERVER_KEY  = "server.key"
      SERVER_CERT = "server.pem"
      CA_DAYS     = 3650
      SERVER_DAYS = 3650
      AGENT_DAYS  = 1825
      PAIR_DAYS   =    1

      def self.dir : String
        Paths.keys
      end

      def self.openssl(args : Array(String)) : Nil
        Shell.run!("openssl", args)
      rescue error : Shell::Error
        raise PKIError.new(error.message)
      end

      def self.with_tmp(&)
        path = File.join(Dir.tempdir, "hotdish-pki-#{Random::Secure.hex(6)}")
        Dir.mkdir_p(path)
        File.chmod(path, 0o700)
        begin
          yield path
        ensure
          FileUtils.rm_rf(path)
        end
      end

      def self.generate_key(path : String) : Nil
        Dir.mkdir_p(File.dirname(path))
        openssl(["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", path])
        File.chmod(path, 0o600)
      end

      def self.request_config(tmp : String, common_name : String, ca : Bool) : String
        path = File.join(tmp, "req.cnf")
        body = String.build do |io|
          io << "[req]\ndistinguished_name = dn\nprompt = no\n"
          io << "x509_extensions = ext\n" if ca
          io << "[dn]\nCN = " << common_name << "\n"
          if ca
            io << "[ext]\nbasicConstraints = critical,CA:TRUE\nkeyUsage = critical,keyCertSign,cRLSign\nsubjectKeyIdentifier = hash\n"
          end
        end
        File.write(path, body)
        path
      end

      def self.ca_path : String
        File.join(dir, CA_CERT)
      end

      def self.ca_key_path : String
        File.join(dir, CA_KEY)
      end

      def self.server_cert_path : String
        File.join(dir, SERVER_CERT)
      end

      def self.server_key_path : String
        File.join(dir, SERVER_KEY)
      end

      def self.ca? : Bool
        File.exists?(ca_path) && File.exists?(ca_key_path)
      end

      def self.ensure_ca : Nil
        return if ca?
        Dir.mkdir_p(dir)
        generate_key(ca_key_path)
        with_tmp do |tmp|
          config = request_config(tmp, "hotdish controller ca", true)
          openssl(["req", "-new", "-x509", "-key", ca_key_path, "-config", config, "-days", CA_DAYS.to_s, "-sha256", "-out", ca_path])
        end
      end

      def self.ensure_server(names : Array(String) = [] of String) : Nil
        ensure_ca
        return if File.exists?(server_cert_path) && File.exists?(server_key_path)
        generate_key(server_key_path)
        with_tmp do |tmp|
          csr = File.join(tmp, "server.csr")
          config = request_config(tmp, "hotdish controller", false)
          openssl(["req", "-new", "-key", server_key_path, "-config", config, "-sha256", "-out", csr])
          sans = ["DNS:localhost", "IP:127.0.0.1"] + names.reject(&.empty?).map { |name| Socket::IPAddress.valid?(name) ? "IP:#{name}" : "DNS:#{name}" }
          extensions = "basicConstraints = CA:FALSE\nkeyUsage = critical,digitalSignature\nextendedKeyUsage = serverAuth\nsubjectAltName = #{sans.uniq.join(",")}\n"
          sign(csr, server_cert_path, extensions, SERVER_DAYS, tmp)
        end
      end

      def self.sign(csr : String, out_path : String, extensions : String, days : Int32, tmp : String) : Nil
        ext_path = File.join(tmp, "sign.ext")
        File.write(ext_path, extensions)
        serial = "0x" + Random::Secure.hex(12)
        openssl(["x509", "-req", "-in", csr, "-CA", ca_path, "-CAkey", ca_key_path, "-set_serial", serial, "-days", days.to_s, "-sha256", "-extfile", ext_path, "-out", out_path])
      end

      def self.sign_agent_csr(csr_pem : String) : String
        ensure_ca
        with_tmp do |tmp|
          csr = File.join(tmp, "agent.csr")
          signed = File.join(tmp, "agent.pem")
          File.write(csr, csr_pem)
          openssl(["req", "-in", csr, "-verify", "-noout"])
          sign(csr, signed, "basicConstraints = CA:FALSE\nkeyUsage = critical,digitalSignature\nextendedKeyUsage = clientAuth\n", AGENT_DAYS, tmp)
          File.read(signed)
        end
      end

      def self.issue_pair(common_name : String, server : Bool) : {String, String}
        ensure_ca
        with_tmp do |tmp|
          key = File.join(tmp, "pair.key")
          csr = File.join(tmp, "pair.csr")
          signed = File.join(tmp, "pair.pem")
          generate_key(key)
          config = request_config(tmp, common_name, false)
          openssl(["req", "-new", "-key", key, "-config", config, "-sha256", "-out", csr])
          usage = server ? "serverAuth" : "clientAuth"
          sign(csr, signed, "basicConstraints = CA:FALSE\nkeyUsage = critical,digitalSignature\nextendedKeyUsage = #{usage}\n", PAIR_DAYS, tmp)
          {File.read(signed), File.read(key)}
        end
      end

      def self.generate_csr(key_path : String, common_name : String) : String
        generate_key(key_path) unless File.exists?(key_path)
        with_tmp do |tmp|
          csr = File.join(tmp, "agent.csr")
          config = request_config(tmp, common_name, false)
          openssl(["req", "-new", "-key", key_path, "-config", config, "-sha256", "-out", csr])
          File.read(csr)
        end
      end

      def self.verify(cert_path : String, ca_path : String, purpose : String? = nil) : Bool
        args = ["verify", "-CAfile", ca_path]
        args.concat(["-purpose", purpose]) if purpose
        args << cert_path
        Shell.run("openssl", args).success?
      end

      def self.der(pem : String) : Bytes
        first = pem.split("-----END CERTIFICATE-----").first
        body = first.lines.reject { |line| line.starts_with?("-----") || line.strip.empty? }.join
        Base64.decode(body)
      end

      def self.fingerprint(pem : String) : String
        Digest::SHA256.hexdigest(der(pem))
      end

      def self.validity(pem_path : String) : {Time, Time}
        result = Shell.run!("openssl", ["x509", "-in", pem_path, "-noout", "-startdate", "-enddate"], timeout: 10.seconds)
        starts = result.stdout.match(/notBefore=(.+)/).try(&.[1].strip) || raise PKIError.new("couldn't find a start date in #{pem_path}")
        ends = result.stdout.match(/notAfter=(.+)/).try(&.[1].strip) || raise PKIError.new("couldn't find an end date in #{pem_path}")
        {parse_openssl_time(starts), parse_openssl_time(ends)}
      end

      def self.not_after(pem : String) : Int64
        result = Shell.run!("openssl", ["x509", "-noout", "-enddate"], input: pem, timeout: 10.seconds)
        text = result.stdout.match(/notAfter=(.+)/).try(&.[1].strip) || raise PKIError.new("couldn't find an end date in the certificate")
        parse_openssl_time(text).to_unix
      end

      def self.public_key(args : Array(String), input : String? = nil) : String
        Shell.run!("openssl", args, input: input, timeout: 10.seconds).stdout.strip
      end

      def self.key_matches?(cert_path : String, key_path : String) : Bool
        from_cert = public_key(["x509", "-in", cert_path, "-noout", "-pubkey"])
        from_key = public_key(["pkey", "-in", key_path, "-pubout"])
        !from_cert.empty? && from_cert == from_key
      end

      def self.parse_openssl_time(text : String) : Time
        Time.parse(text.gsub(/\s+/, " "), "%b %e %H:%M:%S %Y GMT", Time::Location::UTC)
      end

      def self.renewal_due?(not_before : Time, not_after : Time, now : Time = Time.utc, fraction : Float64 = 0.8) : Bool
        total = (not_after - not_before).total_seconds
        total > 0 && (now - not_before).total_seconds >= total * fraction
      end

      def self.rotate_server : Nil
        File.delete?(server_cert_path)
        File.delete?(server_key_path)
      end

      def self.ca_pem : String
        ensure_ca
        File.read(ca_path)
      end

      def self.ca_fingerprint : String
        fingerprint(ca_pem)
      end

      def self.server_pem : String
        File.read(server_cert_path)
      end
    end
  end
end
