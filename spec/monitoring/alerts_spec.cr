require "./support/helpers"

describe Hotdish::Monitoring::Alerts do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  it "fires once per rule and subject and notifies once" do
    3.times { Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "/ is 91% full", 1_i64) }
    alerts = Hotdish::Monitoring::Alerts.firing
    alerts.size.should eq 1
    alerts[0].fingerprint.should eq "host_disk:host:local:/"
    alerts[0].last_notified_at.should eq clock.now
    sink.kinds.should eq ["firing"]
    notification = sink.notifications[0]
    notification.rule_name.should eq "Host disk filling up"
    notification.host.should eq "local"
    notification.status.should eq "firing"
  end

  it "keeps separate alerts for different subjects" do
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:db01", "down")
    Hotdish::Monitoring::Alerts.firing.size.should eq 2
    sink.notifications.size.should eq 2
  end

  it "updates the message of a firing alert without notifying again" do
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "/ is 91% full", 1_i64)
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "/ is 93% full", 1_i64)
    Hotdish::Monitoring::Alerts.firing[0].message.should eq "/ is 93% full"
    sink.notifications.size.should eq 1
  end

  it "does not fire disabled rules" do
    MonitoringSpec.set_rule("host_disk", enabled: false)
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full", 1_i64)
    Hotdish::Monitoring::Alerts.firing.should be_empty
    sink.notifications.should be_empty
  end

  it "resolves, sends a resolved message and allows a new alert afterwards" do
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full", 1_i64)
    clock.advance(120)
    Hotdish::Monitoring::Alerts.resolve("host_disk", "host:local:/")
    Hotdish::Monitoring::Alerts.firing.should be_empty
    resolved = Hotdish::Monitoring::Alerts.history
    resolved.size.should eq 1
    resolved[0].status.should eq "resolved"
    resolved[0].resolved_at.should eq clock.now
    sink.kinds.should eq ["firing", "resolved"]
    sink.notifications.last.status.should eq "resolved"
    sink.notifications.last.resolved_at.should eq clock.now
    Hotdish::Monitoring::Alerts.resolve("host_disk", "host:local:/")
    sink.notifications.size.should eq 2
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:local:/", "full again", 1_i64)
    Hotdish::Monitoring::Alerts.firing.size.should eq 1
    Hotdish::Monitoring::Alerts.history_count.should eq 1
    sink.kinds.should eq ["firing", "resolved", "firing"]
  end

  it "re-notifies every renotify_hours while firing and unacknowledged" do
    Hotdish::Settings.set("alerts.renotify_hours", "4")
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    clock.advance(4 * 3600 - 1)
    Hotdish::Monitoring::Alerts.renotify.should eq 0
    clock.advance(1)
    Hotdish::Monitoring::Alerts.renotify.should eq 1
    sink.kinds.should eq ["firing", "reminder"]
    Hotdish::Monitoring::Alerts.renotify.should eq 0
    clock.advance(4 * 3600)
    Hotdish::Monitoring::Alerts.renotify.should eq 1
    sink.kinds.should eq ["firing", "reminder", "reminder"]
    Hotdish::Monitoring::Alerts.firing[0].last_notified_at.should eq clock.now
  end

  it "stops re-notifying once acknowledged and audits the acknowledgement" do
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    id = Hotdish::Monitoring::Alerts.firing[0].id
    Hotdish::Monitoring::Alerts.acknowledge(id, MonitoringSpec.actor).should be_true
    alert = Hotdish::Monitoring::Alerts.firing[0]
    alert.acknowledged?.should be_true
    alert.acknowledged_by.should eq "tester"
    clock.advance(10 * 3600)
    Hotdish::Monitoring::Alerts.renotify.should eq 0
    sink.kinds.should eq ["firing"]
    entries = Hotdish.db.reader.query_all("SELECT action, actor, target FROM audit_log", as: {String, String, String})
    entries.should eq [{"alert.acknowledge", "tester", "alert:#{id}"}]
    Hotdish::Monitoring::Alerts.acknowledge(id, MonitoringSpec.actor).should be_true
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64).should eq 1
    Hotdish::Monitoring::Alerts.acknowledge(9999_i64, MonitoringSpec.actor).should be_false
  end

  it "does not renotify when the interval is zero" do
    Hotdish::Settings.set("alerts.renotify_hours", "0")
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    clock.advance(100 * 3600)
    Hotdish::Monitoring::Alerts.renotify.should eq 0
  end

  it "still sends resolved messages for acknowledged alerts" do
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    Hotdish::Monitoring::Alerts.acknowledge(Hotdish::Monitoring::Alerts.firing[0].id, MonitoringSpec.actor)
    Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web01")
    sink.kinds.should eq ["firing", "resolved"]
  end

  it "publishes changes on the alerts topic" do
    subscription = Hotdish::Events.hub.subscribe
    Hotdish::Events.hub.listen(subscription, "alerts")
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
    Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web01")
    first = JSON.parse(subscription.channel.receive)
    second = JSON.parse(subscription.channel.receive)
    first["type"].as_s.should eq "fired"
    first["data"]["subject"].as_s.should eq "vm:web01"
    second["type"].as_s.should eq "resolved"
    Hotdish::Events.hub.unsubscribe(subscription)
  end

  it "pages through resolved history newest first" do
    3.times do |index|
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web0#{index}", "down")
      clock.advance(10)
      Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web0#{index}")
    end
    Hotdish::Monitoring::Alerts.history(2, 0).map(&.subject).should eq ["vm:web02", "vm:web01"]
    Hotdish::Monitoring::Alerts.history(2, 2).map(&.subject).should eq ["vm:web00"]
  end
end

describe Hotdish::Monitoring::Rules do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  it "lists the seeded rules" do
    rules = Hotdish::Monitoring::Rules.all
    rules.size.should eq 22
    rules.find! { |rule| rule.key == "vm_crashed" }.enabled.should be_true
    rules.find! { |rule| rule.key == "vm_disk" }.threshold.should eq 90.0
    rules.map(&.key).should contain("snapshot_space")
    rules.map(&.key).should contain("snapshot_disk_low")
    rules.map(&.key).should contain("backup_size_limit")
    rules.map(&.key).should contain("backup_storage_warning")
    rules.find! { |rule| rule.key == "host_ram" }.threshold.should eq 90.0
    rules.find! { |rule| rule.key == "host_ram" }.duration_seconds.should eq 300
  end

  it "updates threshold, duration and enabled with an audit entry" do
    rule = Hotdish::Monitoring::Rules.update("host_ram", 80.0, 600, false, MonitoringSpec.actor)
    rule.threshold.should eq 80.0
    rule.duration_seconds.should eq 600
    rule.enabled.should be_false
    Hotdish.db.reader.query_one("SELECT action FROM audit_log", as: String).should eq "alert_rule.update"
  end

  it "ignores a threshold for rules that don't have one" do
    rule = Hotdish::Monitoring::Rules.update("smart_failure", 5.0, nil, true, MonitoringSpec.actor)
    rule.threshold.should be_nil
  end

  it "resolves only alerts for the given host when a host id is passed" do
    Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down", 1_i64)
    Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web01", host_id: 2_i64)
    Hotdish::Monitoring::Alerts.firing.size.should eq 1
    Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web01", host_id: 1_i64)
    Hotdish::Monitoring::Alerts.firing.should be_empty
  end

  it "rejects a host ram duration longer than the in-memory history" do
    expect_raises(Hotdish::Monitoring::ValidationError, "3600") { Hotdish::Monitoring::Rules.update("host_ram", 90.0, 3601, true, MonitoringSpec.actor) }
    Hotdish::Monitoring::Rules.update("host_ram", 90.0, 3600, true, MonitoringSpec.actor).duration_seconds.should eq 3600
  end

  it "rejects negative values and unknown rules" do
    expect_raises(Hotdish::Monitoring::ValidationError) { Hotdish::Monitoring::Rules.update("host_ram", -1.0, 0, true, MonitoringSpec.actor) }
    expect_raises(Hotdish::Monitoring::ValidationError) { Hotdish::Monitoring::Rules.update("nope", 1.0, 0, true, MonitoringSpec.actor) }
  end
end
