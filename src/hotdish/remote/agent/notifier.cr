require "http/client"
require "email"
require "../remote"
require "../agent_config"

module Hotdish
  module Remote
    module Agent
      abstract class Notifier
        abstract def deliver(config : AgentConfig, title : String, body : String, status : String, rule : String = "panel_unreachable") : Int32
      end

      class ChannelNotifier < Notifier
        TIMEOUT = 10.seconds

        def deliver(config : AgentConfig, title : String, body : String, status : String, rule : String = "panel_unreachable") : Int32
          sent = 0
          config.channels.each do |channel|
            begin
              if channel.kind == "email"
                email(config.smtp, channel, title, body)
              else
                webhook(channel, title, body, status, rule)
              end
              sent += 1
            rescue error
              Log.warn { "couldn't deliver to #{channel.name}: #{error.message}" }
            end
          end
          sent
        end

        def webhook(channel : AgentChannel, title : String, body : String, status : String, rule : String = "panel_unreachable") : Nil
          uri = URI.parse(channel.target.strip)
          raise Error.new("that webhook URL isn't a valid http or https address") unless uri.host && uri.scheme.in?("http", "https")
          headers = HTTP::Headers{"Content-Type" => "application/json"}
          payload = case channel.format
                    when "slack"   then {text: "#{title}: #{body}"}.to_json
                    when "discord" then {content: "#{title}: #{body}"}.to_json
                    when "ntfy"
                      headers = HTTP::Headers{"Content-Type" => "text/plain", "Title" => title, "Priority" => status == "resolved" ? "default" : "high"}
                      body
                    else
                      {rule: rule, status: status, message: body, title: title}.to_json
                    end
          client = HTTP::Client.new(uri)
          client.connect_timeout = TIMEOUT
          client.read_timeout = TIMEOUT
          client.write_timeout = TIMEOUT
          begin
            response = client.post(uri.request_target, headers: headers, body: payload)
            raise Error.new("the webhook answered #{response.status_code}") unless response.status_code < 300
          ensure
            client.close
          end
        end

        def email(smtp : AgentSmtp?, channel : AgentChannel, title : String, body : String) : Nil
          raise Error.new("the panel hasn't synced any smtp settings to this host") unless smtp
          recipients = channel.target.split(/[\s,;]+/).reject(&.empty?)
          recipients = smtp.recipients if recipients.empty?
          raise Error.new("this email channel has no recipients, and no smtp recipients are set either") if recipients.empty?
          domain = smtp.from.split('@').last? || ""
          helo = domain.includes?('.') && domain.matches?(EMail::DOMAIN_FORMAT) ? domain : "localhost.localdomain"
          config = EMail::Client::Config.new(smtp.host, smtp.port, helo_domain: helo)
          mode = case smtp.tls.strip.downcase
                 when "implicit", "smtps", "ssl", "tls" then EMail::Client::TLSMode::SMTPS
                 when "none", "off", ""                 then EMail::Client::TLSMode::NONE
                 else                                        EMail::Client::TLSMode::STARTTLS
                 end
          raise Error.new("smtp login needs encryption, set Encryption to STARTTLS or Implicit TLS on the panel's Integrations page") if mode.none? && !smtp.username.empty?
          config.use_tls(mode)
          config.use_auth(smtp.username, smtp.password) unless smtp.username.empty?
          config.connect_timeout = 10
          config.read_timeout = 15
          config.write_timeout = 15
          message = EMail::Message.new
          message.from(smtp.from)
          message.to(recipients)
          message.subject(title.gsub(/[\r\n]+/, " "))
          message.message(body)
          client = EMail::Client.new(config)
          client.start { send(message) }
        end
      end
    end
  end
end
