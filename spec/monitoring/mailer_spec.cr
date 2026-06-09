require "./support/helpers"

private def configure_smtp(host : String = "mail.example.com", port : Int32 = 587, tls : String = "starttls", username : String = "", from : String = "hotdish@example.com", recipients : String = "ops@example.com, dev@example.com") : Nil
  Hotdish::Settings.set("smtp.host", host)
  Hotdish::Settings.set("smtp.port", port.to_s)
  Hotdish::Settings.set("smtp.tls", tls)
  Hotdish::Settings.set("smtp.username", username)
  Hotdish::Settings.set("smtp.from", from)
  Hotdish::Settings.set("smtp.recipients", recipients)
end

describe Hotdish::Mailer do
  it "is not configured without a host and from address" do
    Hotdish::Mailer.configured?.should be_false
    Hotdish::Settings.set("smtp.host", "mail.example.com")
    Hotdish::Mailer.configured?.should be_false
    Hotdish::Settings.set("smtp.from", "hotdish@example.com")
    Hotdish::Mailer.configured?.should be_true
  end

  it "maps starttls settings" do
    configure_smtp
    config = Hotdish::Mailer.build_config
    config.host.should eq "mail.example.com"
    config.port.should eq 587
    config.use_starttls?.should be_true
    config.use_smtps?.should be_false
    config.use_auth?.should be_false
    config.helo_domain.should eq "example.com"
  end

  it "maps implicit tls settings" do
    configure_smtp(port: 465, tls: "implicit")
    config = Hotdish::Mailer.build_config
    config.use_smtps?.should be_true
    config.use_starttls?.should be_false
    config.port.should eq 465
  end

  it "maps the none tls mode" do
    configure_smtp(port: 25, tls: "none")
    config = Hotdish::Mailer.build_config
    config.use_smtps?.should be_false
    config.use_starttls?.should be_false
  end

  it "uses credentials with the decrypted password when a username is set" do
    configure_smtp(username: "mailer")
    Hotdish::Settings.set_secret("smtp.password", "s3cret")
    config = Hotdish::Mailer.build_config
    config.use_auth?.should be_true
    config.auth_id.should eq "mailer"
    config.auth_password.should eq "s3cret"
  end

  it "refuses a login without encryption" do
    configure_smtp(username: "mailer", tls: "none")
    expect_raises(Hotdish::Mailer::Error, "needs encryption") { Hotdish::Mailer.build_config }
  end

  it "sets timeouts so a dead server can't hang the engine" do
    configure_smtp
    config = Hotdish::Mailer.build_config
    config.connect_timeout.should eq 10.seconds
    config.read_timeout.should eq 15.seconds
    config.write_timeout.should eq 15.seconds
  end

  it "falls back to a valid helo domain" do
    configure_smtp(from: "root@localhost")
    Hotdish::Mailer.helo_domain.should eq "localhost.localdomain"
  end

  it "builds messages from the configured sender to the recipient list" do
    configure_smtp
    message = Hotdish::Mailer.build_message("[firing] Disk\nfull", "body text", Hotdish::Mailer.recipients).validate!
    message.mail_from.addr.should eq "hotdish@example.com"
    message.recipients.map(&.addr).should eq ["ops@example.com", "dev@example.com"]
    message.to_s.should contain "Subject: [firing] Disk full"
    message.to_s.should contain "body text"
  end

  it "refuses to send without configuration or recipients" do
    expect_raises(Hotdish::Mailer::Error, "aren't set") { Hotdish::Mailer.deliver("subject", "body") }
    configure_smtp(recipients: "")
    expect_raises(Hotdish::Mailer::Error, "no email recipients") { Hotdish::Mailer.deliver("subject", "body") }
  end

  it "wraps connection failures in a mailer error" do
    configure_smtp(host: "127.0.0.1", port: 1, tls: "none")
    expect_raises(Hotdish::Mailer::Error, "sending the email failed") { Hotdish::Mailer.deliver("subject", "body") }
  end

  it "delivers through a plain smtp server and returns the server response" do
    received = [] of String
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    spawn do
      while client = server.accept?
        client.puts "220 fake ESMTP"
        in_data = false
        while line = client.gets
          if in_data
            if line.chomp == "."
              in_data = false
              client.puts "250 2.0.0 Ok: queued as ABC123"
            else
              received << line.chomp
            end
            next
          end
          received << line.chomp
          case line.upcase
          when .starts_with?("EHLO") then client.puts "250 fake"
          when .starts_with?("DATA") then (client.puts "354 go"; in_data = true)
          when .starts_with?("QUIT") then (client.puts "221 bye"; break)
          else                            client.puts "250 ok"
          end
        end
        client.close
      end
    end
    configure_smtp(host: "127.0.0.1", port: port, tls: "none")
    response = Hotdish::Mailer.deliver("[test] Test alert", "hello there")
    response.should eq "250 2.0.0 Ok: queued as ABC123"
    received.should contain "MAIL FROM:<hotdish@example.com>"
    received.should contain "RCPT TO:<ops@example.com>"
    received.should contain "RCPT TO:<dev@example.com>"
    received.should contain "Subject: [test] Test alert"
    received.should contain "hello there"
    Hotdish::Mailer.deliver("again", "body", ["only@example.com"]).should eq "250 2.0.0 Ok: queued as ABC123"
    received.should contain "RCPT TO:<only@example.com>"
    server.close
  end

  it "reports the server's refusal" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    spawn do
      while client = server.accept?
        client.puts "220 fake ESMTP"
        while line = client.gets
          case line.upcase
          when .starts_with?("EHLO") then client.puts "250 fake"
          when .starts_with?("RCPT") then client.puts "550 5.1.1 no such user"
          when .starts_with?("QUIT") then (client.puts "221 bye"; break)
          else                            client.puts "250 ok"
          end
        end
        client.close
      end
    end
    configure_smtp(host: "127.0.0.1", port: port, tls: "none")
    expect_raises(Hotdish::Mailer::Error, "550 5.1.1 no such user") { Hotdish::Mailer.deliver("subject", "body") }
    server.close
  end
end
