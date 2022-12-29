require "../spec_helper"
require "../../src/hotdish/realtime/idle_guard"
require "./support/stubs"

describe Hotdish::Realtime::IdleGuard do
  it "expires after the limit with no activity" do
    clock = RealtimeSpec::FakeClock.new
    guard = Hotdish::Realtime::IdleGuard.new(30.minutes, clock.clock)
    guard.expired?.should be_false
    clock.advance(29.minutes)
    guard.expired?.should be_false
    clock.advance(1.minute)
    guard.expired?.should be_true
  end

  it "resets when touched" do
    clock = RealtimeSpec::FakeClock.new
    guard = Hotdish::Realtime::IdleGuard.new(30.minutes, clock.clock)
    clock.advance(25.minutes)
    guard.touch
    clock.advance(25.minutes)
    guard.expired?.should be_false
    guard.idle_for.should eq(25.minutes)
    guard.remaining.should eq(5.minutes)
  end

  it "never expires with a zero limit" do
    clock = RealtimeSpec::FakeClock.new
    guard = Hotdish::Realtime::IdleGuard.new(Time::Span.zero, clock.clock)
    clock.advance(10.days)
    guard.expired?.should be_false
  end
end
