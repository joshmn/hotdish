require "./support/helpers"

record CapturedRequest, method : String, path : String, headers : HTTP::Headers, body : String

private def capture_server(requests : Array(CapturedRequest), status : Int32 = 200, & : Int32 ->) : Nil
  handler = ->(context : HTTP::Server::Context) do
    requests << CapturedRequest.new(context.request.method, context.request.resource, context.request.headers, context.request.body.try(&.gets_to_end) || "")
    context.response.status_code = status
    context.response.print "ok"
    nil
  end
  MonitoringSpec.with_server(handler) { |port| yield port }
end

private def notification(kind : String = "firing", status : String = "firing") : Hotdish::Monitoring::Notification
  Hotdish::Monitoring::Notification.new(kind, "host_disk", "Host disk filling up", "host:local:/", status, "/ is 91% full (limit 85%)", "local", 1_800_000_000_i64, status == "resolved" ? 1_800_000_600_i64 : nil)
end

describe Hotdish::Monitoring::Webhook do
  it "builds slack payloads" do
    request = Hotdish::Monitoring::Webhook.build("slack", notification)
    JSON.parse(request.body).as_h.keys.should eq ["text"]
    JSON.parse(request.body)["text"].as_s.should eq "[firing] Host disk filling up: / is 91% full (limit 85%) (/ on local)"
    request.headers["Content-Type"].should eq "application/json"
  end

  it "builds discord payloads" do
    request = Hotdish::Monitoring::Webhook.build("discord", notification("resolved", "resolved"))
    parsed = JSON.parse(request.body)
    parsed.as_h.keys.should eq ["content"]
    parsed["content"].as_s.should start_with "[resolved] Host disk filling up"
  end

  it "builds ntfy requests with a text body and headers" do
    request = Hotdish::Monitoring::Webhook.build("ntfy", notification)
    request.headers["Content-Type"].should eq "text/plain"
    request.headers["Title"].should eq "[firing] Host disk filling up: / on local"
    request.headers["Priority"].should eq "high"
    request.headers["Tags"].should eq "rotating_light"
    request.body.should contain "/ is 91% full (limit 85%)"
    request.body.should contain "Host: local"
    resolved = Hotdish::Monitoring::Webhook.build("ntfy", notification("resolved", "resolved"))
    resolved.headers["Priority"].should eq "default"
    resolved.headers["Tags"].should eq "white_check_mark"
  end

  it "builds generic json payloads" do
    parsed = JSON.parse(Hotdish::Monitoring::Webhook.build("generic", notification).body)
    parsed.as_h.keys.should eq ["rule", "subject", "status", "message", "host", "started_at", "resolved_at"]
    parsed["rule"].as_s.should eq "host_disk"
    parsed["subject"].as_s.should eq "host:local:/"
    parsed["status"].as_s.should eq "firing"
    parsed["host"].as_s.should eq "local"
    parsed["started_at"].as_s.should eq "2027-01-15T08:00:00Z"
    parsed["resolved_at"].raw.should be_nil
    resolved = JSON.parse(Hotdish::Monitoring::Webhook.build("generic", notification("resolved", "resolved")).body)
    resolved["status"].as_s.should eq "resolved"
    resolved["resolved_at"].as_s.should eq "2027-01-15T08:10:00Z"
  end

  it "rejects unknown formats" do
    expect_raises(Hotdish::Monitoring::Webhook::Error) { Hotdish::Monitoring::Webhook.build("irc", notification) }
  end

  it "posts the built request to the url" do
    requests = [] of CapturedRequest
    capture_server(requests) do |port|
      Hotdish::Monitoring::Webhook.deliver("slack", "http://127.0.0.1:#{port}/hook?token=abc", notification).should eq 200
    end
    requests.size.should eq 1
    requests[0].method.should eq "POST"
    requests[0].path.should eq "/hook?token=abc"
    requests[0].headers["Content-Type"].should eq "application/json"
    JSON.parse(requests[0].body)["text"].as_s.should start_with "[firing]"
  end

  it "sends ntfy as a plain text post" do
    requests = [] of CapturedRequest
    capture_server(requests) do |port|
      Hotdish::Monitoring::Webhook.deliver("ntfy", "http://127.0.0.1:#{port}/hotdish", notification)
    end
    requests[0].path.should eq "/hotdish"
    requests[0].headers["Title"].should eq "[firing] Host disk filling up: / on local"
    requests[0].body.should start_with "/ is 91% full"
  end

  it "raises on a non-2xx answer" do
    requests = [] of CapturedRequest
    capture_server(requests, 500) do |port|
      expect_raises(Hotdish::Monitoring::Webhook::Error, "500") do
        Hotdish::Monitoring::Webhook.deliver("generic", "http://127.0.0.1:#{port}/", notification)
      end
    end
  end

  it "raises when nothing is listening and rejects bad urls" do
    expect_raises(Hotdish::Monitoring::Webhook::Error) { Hotdish::Monitoring::Webhook.deliver("generic", "http://127.0.0.1:1/", notification) }
    expect_raises(Hotdish::Monitoring::Webhook::Error) { Hotdish::Monitoring::Webhook.deliver("generic", "ftp://example.com/", notification) }
    Hotdish::Monitoring::Webhook.valid_url?("https://hooks.example.com/x").should be_true
    Hotdish::Monitoring::Webhook.valid_url?("javascript:alert(1)").should be_false
    Hotdish::Monitoring::Webhook.valid_url?("").should be_false
  end
end

describe Hotdish::Monitoring::AlertChannels do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  it "creates webhook and email channels with an audit entry" do
    hook = Hotdish::Monitoring::AlertChannels.create("Team chat", "slack", " https://hooks.example.com/x ", MonitoringSpec.actor)
    hook.kind.should eq "webhook"
    hook.format.should eq "slack"
    hook.target.should eq "https://hooks.example.com/x"
    mail = Hotdish::Monitoring::AlertChannels.create("Ops", "email", "a@example.com, b@example.com;c@example.com", MonitoringSpec.actor)
    mail.kind.should eq "email"
    mail.format.should eq "email"
    mail.recipients.should eq ["a@example.com", "b@example.com", "c@example.com"]
    Hotdish::Monitoring::AlertChannels.all.size.should eq 2
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'alert_channel.create'", as: Int64).should eq 2
  end

  it "validates names, types, urls and recipients" do
    actor = MonitoringSpec.actor
    expect_raises(Hotdish::Monitoring::ValidationError) { Hotdish::Monitoring::AlertChannels.create("", "slack", "https://x.example.com", actor) }
    expect_raises(Hotdish::Monitoring::ValidationError) { Hotdish::Monitoring::AlertChannels.create("x", "pager", "https://x.example.com", actor) }
    expect_raises(Hotdish::Monitoring::ValidationError) { Hotdish::Monitoring::AlertChannels.create("x", "slack", "not a url", actor) }
    expect_raises(Hotdish::Monitoring::ValidationError, "nope") { Hotdish::Monitoring::AlertChannels.create("x", "email", "ok@example.com, nope", actor) }
  end

  it "allows an email channel with no recipients so the smtp recipients are used" do
    channel = Hotdish::Monitoring::AlertChannels.create("Default mail", "email", "", MonitoringSpec.actor)
    channel.recipients.should be_empty
  end

  it "toggles and deletes channels" do
    channel = Hotdish::Monitoring::AlertChannels.create("Team chat", "slack", "https://hooks.example.com/x", MonitoringSpec.actor)
    Hotdish::Monitoring::AlertChannels.set_enabled(channel.id, false, MonitoringSpec.actor).should be_true
    Hotdish::Monitoring::AlertChannels.enabled.should be_empty
    Hotdish::Monitoring::AlertChannels.set_enabled(channel.id, true, MonitoringSpec.actor)
    Hotdish::Monitoring::AlertChannels.enabled.size.should eq 1
    Hotdish::Monitoring::AlertChannels.delete(channel.id, MonitoringSpec.actor).should be_true
    Hotdish::Monitoring::AlertChannels.delete(channel.id, MonitoringSpec.actor).should be_false
    Hotdish::Monitoring::AlertChannels.all.should be_empty
  end

  it "sends a sample alert on test" do
    requests = [] of CapturedRequest
    capture_server(requests) do |port|
      channel = Hotdish::Monitoring::AlertChannels.create("Chat", "generic", "http://127.0.0.1:#{port}/in", MonitoringSpec.actor)
      Hotdish::Monitoring::AlertChannels.test(channel.id, MonitoringSpec.actor).should eq "Webhook answered 200."
    end
    parsed = JSON.parse(requests[0].body)
    parsed["rule"].as_s.should eq "test"
    parsed["message"].as_s.should eq "This is a test alert from Hot Dish. If you can read it, this channel works."
  end

  it "reports a failing test and audits it" do
    channel = Hotdish::Monitoring::AlertChannels.create("Chat", "generic", "http://127.0.0.1:1/in", MonitoringSpec.actor)
    expect_raises(Hotdish::Monitoring::Webhook::Error) { Hotdish::Monitoring::AlertChannels.test(channel.id, MonitoringSpec.actor) }
    Hotdish.db.reader.query_one("SELECT result FROM audit_log WHERE action = 'alert_channel.test'", as: String).should eq "failed"
  end

  it "delivers to every enabled channel and logs failures instead of raising" do
    requests = [] of CapturedRequest
    capture_server(requests) do |port|
      Hotdish::Monitoring::AlertChannels.create("Good", "slack", "http://127.0.0.1:#{port}/a", MonitoringSpec.actor)
      Hotdish::Monitoring::AlertChannels.create("Dead", "discord", "http://127.0.0.1:1/b", MonitoringSpec.actor)
      off = Hotdish::Monitoring::AlertChannels.create("Off", "generic", "http://127.0.0.1:#{port}/c", MonitoringSpec.actor)
      Hotdish::Monitoring::AlertChannels.set_enabled(off.id, false, MonitoringSpec.actor)
      results = Hotdish::Monitoring::Notifier.deliver(notification)
      results.map(&.ok).sort_by { |ok| ok ? 1 : 0 }.should eq [false, true]
    end
    requests.map(&.path).should eq ["/a"]
  end

  it "delivers from the default sink in a fiber and stamps last_notified_at only after a channel took it" do
    requests = [] of CapturedRequest
    capture_server(requests) do |port|
      Hotdish::Monitoring::AlertChannels.create("Chat", "slack", "http://127.0.0.1:#{port}/a", MonitoringSpec.actor)
      Hotdish::Monitoring::Notifier.reset!
      started = Time.instant
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
      (Time.instant - started).should be < 1.seconds
      Hotdish::Monitoring::Alerts.firing[0].last_notified_at.should be_nil
      50.times do
        break if Hotdish::Monitoring::Alerts.firing[0].last_notified_at
        sleep 20.milliseconds
      end
    end
    requests.size.should eq 1
    Hotdish::Monitoring::Alerts.firing[0].last_notified_at.should eq clock.now
  end

  it "retries on the next tick when no channel took the notification" do
    sink.succeed = false
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    Hotdish::Monitoring::Alerts.firing[0].last_notified_at.should be_nil
    Hotdish::Monitoring::Alerts.renotify.should eq 1
    sink.kinds.should eq ["firing", "firing"]
    sink.succeed = true
    Hotdish::Monitoring::Alerts.renotify.should eq 1
    Hotdish::Monitoring::Alerts.firing[0].last_notified_at.should eq clock.now
    Hotdish::Monitoring::Alerts.renotify.should eq 0
  end

  it "does not dispatch again while a delivery is still pending" do
    held = [] of Hotdish::Monitoring::Notification
    Hotdish::Monitoring::Notifier.sink = ->(notification : Hotdish::Monitoring::Notification) { held << notification; nil }
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    Hotdish::Monitoring::Alerts.renotify.should eq 0
    held.size.should eq 1
    Hotdish::Monitoring::Notifier.finish(held[0], true)
    Hotdish::Monitoring::Alerts.renotify.should eq 0
  end

  it "sends to the smtp recipients when smtp is configured and there is no email channel" do
    Hotdish::Settings.set("smtp.host", "127.0.0.1")
    Hotdish::Settings.set("smtp.from", "hotdish@example.com")
    Hotdish::Settings.set("smtp.recipients", "ops@example.com")
    Hotdish::Monitoring::Notifier.targets.map(&.name).should eq ["SMTP recipients"]
    Hotdish::Monitoring::AlertChannels.create("Mail", "email", "", MonitoringSpec.actor)
    Hotdish::Monitoring::Notifier.targets.map(&.name).should eq ["Mail"]
  end

  it "puts the subject in the email subject" do
    notification("firing").headline.should eq "[firing] Host disk filling up: / on local"
  end

  it "uses smtp recipients and reports mail errors for email channels without smtp set up" do
    channel = Hotdish::Monitoring::AlertChannels.create("Mail", "email", "", MonitoringSpec.actor)
    expect_raises(Hotdish::Mailer::Error) { Hotdish::Monitoring::AlertChannels.test(channel.id, MonitoringSpec.actor) }
  end
end
