module Hotdish
  module Monitoring
    class Services
      getter store = Store.new
      property clock : Proc(Time) = -> { Time.utc }
      getter started = Atomic(Bool).new(false)
      getter timed_calls = TimedCall.new
      getter rollup = Rollup.new
      getter dead_man = DeadMan.new
      property reconciler = AlertReconciler.new
      getter pending_notifications = Set(Int64).new
      getter sampling = Set(Int64).new
      getter checking_agents = Set(Int64).new
      getter hardware_known = Set(Int64).new
      getter hardware_mutex = Mutex.new
    end
  end
end
