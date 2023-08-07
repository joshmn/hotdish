require "../remote"
require "../pki"
require "../tls"
require "../enrollment"
require "./link"

module Hotdish
  module Remote
    module Agent
      record EnrollResult, host_id : Int64, host_name : String, controller_fingerprint : String

      def self.enroll(panel_url : String, token : String) : EnrollResult
        token = token.strip
        parsed = Enrollment.parse(token) || raise EnrollmentError.new("that isn't an enrollment token")
        host, port = TLS.parse_url(panel_url)
        Dir.mkdir_p(Files.dir)
        File.chmod(Files.dir, 0o700)
        ca = fetch_ca(host, port)
        raise EnrollmentError.new("the panel's CA doesn't match the fingerprint in the token, so enrollment stopped") unless PKI.fingerprint(ca) == parsed[1]
        File.write(Files.ca, ca)
        csr = PKI.generate_csr(Files.key, "hotdish-agent")
        result = submit(host, port, token, csr)
        raise EnrollmentError.new("the panel signed with a different CA than the token names") unless PKI.fingerprint(result.ca) == parsed[1]
        File.write(Files.certificate, result.certificate)
        File.write(Files.controller, result.controller)
        raise EnrollmentError.new("the signed certificate doesn't chain to the CA") unless PKI.verify(Files.certificate, Files.ca)
        raise EnrollmentError.new("the controller certificate doesn't chain to the CA") unless PKI.verify(Files.controller, Files.ca)
        Files.save_link(Link.new("https://#{host}:#{port}", result.host_id, result.host_name))
        EnrollResult.new(result.host_id, result.host_name, PKI.fingerprint(result.controller))
      rescue error : OpenSSL::SSL::Error | IO::Error | Socket::Error
        raise EnrollmentError.new("couldn't reach the panel at #{panel_url}: #{error.message}")
      end

      def self.fetch_ca(host : String, port : Int32) : String
        client = TLS.http(host, port, TLS.unverified_client)
        begin
          response = client.get("/agent/ca")
          raise EnrollmentError.new("the panel answered #{response.status_code} when asked for its CA") unless response.status_code == 200
          response.body
        ensure
          client.close
        end
      end

      def self.submit(host : String, port : Int32, token : String, csr : String) : Enrollment::Result
        client = TLS.http(host, port, TLS.pinned_client(Files.ca))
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
