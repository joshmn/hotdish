require "../../files"
require "../remote"
require "../pki"
require "../tls"
require "../enrollment"
require "./link"

module Hotdish
  module Remote
    module Agent
      CA_LIMIT = 64 * 1024

      record EnrollResult, host_id : Int64, host_name : String, controller_fingerprint : String

      def self.enroll(panel_url : String, token : String) : EnrollResult
        token = token.strip
        parsed = Enrollment.parse(token) || raise EnrollmentError.new("that isn't an enrollment token")
        host, port = TLS.parse_url(panel_url)
        Dir.mkdir_p(Files.dir)
        File.chmod(Files.dir, 0o700)
        ca = fetch_ca(host, port)
        raise EnrollmentError.new("the panel's CA doesn't match the fingerprint in the token, so enrollment stopped") unless PKI.fingerprint(ca) == parsed[1]
        staged = [Files.ca, Files.key, Files.certificate, Files.controller].map { |path| "#{path}.new" }
        begin
          File.write(staged[0], ca, perm: 0o600)
          csr = PKI.generate_csr(staged[1], "hotdish-agent")
          result = submit(host, port, token, csr, staged[0])
          raise EnrollmentError.new("the panel signed with a different CA than the token names") unless PKI.fingerprint(result.ca) == parsed[1]
          File.write(staged[2], result.certificate, perm: 0o600)
          File.write(staged[3], result.controller, perm: 0o600)
          raise EnrollmentError.new("the signed certificate doesn't chain to the CA") unless PKI.verify(staged[2], staged[0])
          raise EnrollmentError.new("the controller certificate doesn't chain to the CA") unless PKI.verify(staged[3], staged[0], "sslserver")
          [Files.ca, Files.key, Files.certificate, Files.controller].each_with_index { |path, index| File.rename(staged[index], path) }
        ensure
          staged.each { |path| Hotdish.delete_file?(path) }
        end
        Files.save_link(Link.new("https://#{host}:#{port}", result.host_id, result.host_name))
        EnrollResult.new(result.host_id, result.host_name, PKI.fingerprint(result.controller))
      rescue error : OpenSSL::SSL::Error | IO::Error | Socket::Error
        raise EnrollmentError.new("couldn't reach the panel at #{panel_url}: #{error.message}")
      end

      def self.fetch_ca(host : String, port : Int32) : String
        client = TLS.http(host, port, TLS.unverified_client)
        begin
          client.get("/agent/ca") do |response|
            raise EnrollmentError.new("the panel answered #{response.status_code} when asked for its CA") unless response.status_code == 200
            body = IO::Memory.new
            copied = IO.copy(IO::Sized.new(response.body_io, CA_LIMIT + 1), body)
            raise EnrollmentError.new("the panel's CA is over #{CA_LIMIT} bytes, so it was rejected") if copied > CA_LIMIT
            return body.to_s
          end
          raise EnrollmentError.new("the panel sent no CA")
        ensure
          client.close
        end
      end

      def self.submit(host : String, port : Int32, token : String, csr : String, ca_path : String = Files.ca) : Enrollment::Result
        client = TLS.http(host, port, TLS.pinned_client(ca_path))
        begin
          response = client.post("/agent/enroll", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: {token: token, csr: csr}.to_json)
          unless response.status_code == 200
            message = JSON.parse(response.body)["error"]?.try(&.as_s?) rescue nil
            raise EnrollmentError.new(message || "the panel turned down enrollment (#{response.status_code})")
          end
          Enrollment::Result.from_json(response.body)
        ensure
          client.close
        end
      end
    end
  end
end
