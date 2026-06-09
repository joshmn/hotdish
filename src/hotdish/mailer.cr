require "email"
require "log"

module Hotdish
  module Mailer
    class Error < Exception
    end

    TIMEOUT_SECONDS = 15

    def self.configured? : Bool
      !Settings.string("smtp.host").strip.empty? && !Settings.string("smtp.from").strip.empty?
    end

    def self.recipients : Array(String)
      Settings.list("smtp.recipients")
    end

    def self.tls_mode : EMail::Client::TLSMode
      case Settings.string("smtp.tls").strip.downcase
      when "implicit", "smtps", "ssl", "tls" then EMail::Client::TLSMode::SMTPS
      when "none", "off", ""                 then EMail::Client::TLSMode::NONE
      else                                        EMail::Client::TLSMode::STARTTLS
      end
    end

    def self.helo_domain : String
      domain = Settings.string("smtp.from").strip.split('@').last?.to_s
      domain.includes?('.') && domain.matches?(EMail::DOMAIN_FORMAT) ? domain : "localhost.localdomain"
    end

    def self.build_config(log : ::Log? = nil) : EMail::Client::Config
      raise Error.new("the SMTP host and From address aren't set, add them under Integrations") unless configured?
      config = EMail::Client::Config.new(Settings.string("smtp.host").strip, Settings.int("smtp.port"), helo_domain: helo_domain)
      username = Settings.string("smtp.username")
      raise Error.new("SMTP login needs encryption, set Encryption to STARTTLS or Implicit TLS") if !username.empty? && tls_mode.none?
      config.use_tls(tls_mode)
      password = Settings.secret("smtp.password")
      config.use_auth(username, password || "") unless username.empty?
      config.dns_timeout = 5
      config.connect_timeout = 10
      config.read_timeout = TIMEOUT_SECONDS
      config.write_timeout = TIMEOUT_SECONDS
      config.log = log if log
      config
    end

    def self.build_message(subject : String, body : String, recipients : Array(String)) : EMail::Message
      message = EMail::Message.new
      message.from(Settings.string("smtp.from").strip)
      message.to(recipients)
      message.subject(subject.gsub(/[\r\n]+/, " "))
      message.message(body)
      message
    end

    def self.deliver(subject : String, body : String, recipients : Array(String)? = nil) : String
      raise Error.new("the SMTP host and From address aren't set, add them under Integrations") unless configured?
      to = recipients || self.recipients
      raise Error.new("there are no email recipients to send to") if to.empty?
      backend = ::Log::MemoryBackend.new
      capture = ::Log.new("mailer", backend, ::Log::Severity::Debug)
      config = build_config(capture)
      sent = false
      begin
        client = EMail::Client.new(config)
        message = build_message(subject, body, to)
        client.start { sent = send(message) }
      rescue error : Error
        raise error
      rescue error
        raise Error.new("sending the email failed: #{error.message}")
      end
      lines = backend.entries.map(&.message)
      raise Error.new(failure_text(lines)) unless sent
      lines.reverse.find(&.includes?("<-- DATA")).try(&.sub(/\A.*<-- DATA\s*/, "")) || "the mail server accepted it for #{to.size} recipient#{to.size == 1 ? "" : "s"}"
    end

    def self.failure_text(lines : Array(String)) : String
      errors = lines.select(&.matches?(/<-- \w+ [45]\d\d/)).map(&.sub(/\A.*<-- /, ""))
      errors.empty? ? "the mail server refused the message" : "the mail server said: #{errors.last}"
    end
  end
end
