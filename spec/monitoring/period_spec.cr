require "./support/helpers"

describe Hotdish::Monitoring::Period do
  now = MonitoringSpec::BASE

  it "builds every preset ending now" do
    Hotdish::Monitoring::Period.keys.should eq ["5m", "15m", "30m", "1h", "3h", "6h", "12h", "24h", "3d", "7d", "14d", "30d", "90d"]
    period = Hotdish::Monitoring::Period.preset("6h", now)
    period.from.should eq now - 6 * 3600
    period.to.should eq now
    period.custom?.should be_false
    Hotdish::Monitoring::Period.labels["1h"].should eq "Last hour"
    Hotdish::Monitoring::Period.range_list.should eq "5m, 15m, 30m, 1h, 3h, 6h, 12h, 24h, 3d, 7d, 14d, 30d or 90d"
  end

  it "accepts a custom range and clamps the end to now" do
    period = Hotdish::Monitoring::Period.custom((now - 7200).to_s, (now + 500).to_s, now).as(Hotdish::Monitoring::Period)
    period.custom?.should be_true
    period.from.should eq now - 7200
    period.to.should eq now
  end

  it "explains what's wrong with a custom range" do
    custom = ->(from : String?, to : String?) { Hotdish::Monitoring::Period.custom(from, to, now) }
    custom.call("abc", now.to_s).should eq "from and to have to be unix timestamps in seconds"
    custom.call((now - 60).to_s, nil).should eq "from and to have to be unix timestamps in seconds"
    custom.call((now - 60).to_s, (now - 120).to_s).should eq "the end has to be after the start"
    custom.call((now - 60).to_s, (now - 60).to_s).should eq "the end has to be after the start"
    custom.call((now + 10).to_s, (now + 100).to_s).should eq "the start can't be in the future"
    custom.call((now - 30).to_s, now.to_s).should eq "a custom range has to be at least a minute long"
    custom.call((now - 100 * 86400).to_s, (now - 5 * 86400).to_s).should eq "a custom range can't be longer than 90 days"
    custom.call((now - 91 * 86400).to_s, (now - 89 * 86400).to_s).should eq "history only goes back 90 days"
    custom.call((now - 90 * 86400).to_s, now.to_s).should be_a(Hotdish::Monitoring::Period)
  end

  it "prefers a preset, then a custom range, then the default" do
    period, error = Hotdish::Monitoring::Period.resolve("6h", (now - 600).to_s, now.to_s, now)
    period.key.should eq "6h"
    error.should be_nil
    period, error = Hotdish::Monitoring::Period.resolve("custom", (now - 600).to_s, now.to_s, now)
    period.key.should eq "custom"
    period.from.should eq now - 600
    period, error = Hotdish::Monitoring::Period.resolve("", (now - 600).to_s, now.to_s, now)
    period.key.should eq "custom"
    period, error = Hotdish::Monitoring::Period.resolve("", now.to_s, (now - 600).to_s, now)
    period.key.should eq "1h"
    error.should eq "the end has to be after the start"
    period, error = Hotdish::Monitoring::Period.resolve("9y", nil, nil, now)
    period.key.should eq "1h"
    error.should be_nil
  end
end
