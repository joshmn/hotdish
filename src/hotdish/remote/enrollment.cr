require "digest/sha256"
require "./remote"
require "./pki"

module Hotdish
  module Remote
    module Enrollment
      TTL         = 1.hour
      NAME_FORMAT = /\A[a-z0-9][a-z0-9._-]{0,62}\z/i

      record Result, host_id : Int64, host_name : String, certificate : String, ca : String, controller : String do
        include JSON::Serializable
      end

      def self.hash(token : String) : String
        Digest::SHA256.hexdigest(token)
      end

      def self.parse(token : String) : {String, String}?
        random, dot, fingerprint = token.partition('.')
        return nil if random.empty? || dot.empty? || fingerprint.size != 64 || !fingerprint.matches?(/\A[0-9a-f]+\z/)
        {random, fingerprint}
      end

      def self.check_name(name : String) : Nil
        raise EnrollmentError.new("host names are letters, numbers, dots, dashes and underscores") unless name.matches?(NAME_FORMAT)
        existing = Hotdish.db.reader.query_one?("SELECT kind FROM hosts WHERE name = ?", name, as: String)
        raise EnrollmentError.new("#{name} is the host the panel runs on, so it doesn't enroll") if existing == "local"
        raise EnrollmentError.new("#{name} can't be enrolled") if existing && existing != "remote"
      end

      def self.create_token(host_name : String, actor : Audit::Actor, now : Time = Time.utc) : String
        name = host_name.strip
        check_name(name)
        PKI.ensure_ca
        token = "#{Random::Secure.urlsafe_base64(24)}.#{PKI.ca_fingerprint}"
        Hotdish.db.writer.exec("INSERT INTO enrollment_tokens (host_name, token_hash, expires_at) VALUES (?, ?, ?)", name, hash(token), (now + TTL).to_unix)
        Audit.record("host.enroll_token", actor, target: "host:#{name}", details: {"expires_in" => "1h"})
        token
      end

      def self.redeem(token : String, csr_pem : String, now : Time = Time.utc) : Result
        parsed = parse(token) || raise EnrollmentError.new("that token isn't valid")
        raise EnrollmentError.new("that token isn't valid") unless parsed[1] == PKI.ca_fingerprint
        digest = hash(token)
        name = Hotdish.db.reader.query_one?("SELECT host_name FROM enrollment_tokens WHERE token_hash = ?", digest, as: String)
        raise EnrollmentError.new("that token isn't valid") unless name
        claimed = Hotdish.db.writer.exec("UPDATE enrollment_tokens SET used_at = ? WHERE token_hash = ? AND used_at IS NULL AND expires_at > ?", now.to_unix, digest, now.to_unix).rows_affected
        raise EnrollmentError.new("that token has already been used or has expired") unless claimed == 1
        begin
          check_name(name)
          PKI.ensure_server
          certificate = PKI.sign_agent_csr(csr_pem)
        rescue error
          Hotdish.db.writer.exec("UPDATE enrollment_tokens SET used_at = NULL WHERE token_hash = ?", digest)
          raise EnrollmentError.new("couldn't sign the request: #{error.message}")
        end
        fingerprint = PKI.fingerprint(certificate)
        not_after = PKI.not_after(certificate)
        host_id = Hotdish.db.transaction do |conn|
          conn.query_one?(<<-SQL, name, fingerprint, not_after, as: Int64)
            INSERT INTO hosts (name, kind, cert_fingerprint, cert_not_after, status) VALUES (?, 'remote', ?, ?, 'offline')
            ON CONFLICT (name) DO UPDATE SET cert_fingerprint = excluded.cert_fingerprint, cert_not_after = excluded.cert_not_after, status = 'offline',
              smart_report = NULL, smart_checked_at = NULL, pending_updates = NULL, updates_checked_at = NULL, tailscale_ssh_state = NULL
              WHERE hosts.kind = 'remote'
            RETURNING id
            SQL
        end
        unless host_id
          Hotdish.db.writer.exec("UPDATE enrollment_tokens SET used_at = NULL WHERE token_hash = ?", digest)
          raise EnrollmentError.new("#{name} can't be enrolled")
        end
        Audit.record("host.enroll", Audit::Actor.new("agent:#{name}"), target: "host:#{name}", details: {"fingerprint" => fingerprint})
        Result.new(host_id, name, certificate, PKI.ca_pem, PKI.server_pem)
      end
    end
  end
end
