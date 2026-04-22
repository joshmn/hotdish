module Hotdish
  module Checkins
    HEARTBEAT_KEY     = "agent.heartbeat_seconds"
    SAMPLE_KEY        = "agent.sample_seconds"
    HEARTBEAT_DEFAULT =  15
    HEARTBEAT_MIN     =   2
    HEARTBEAT_MAX     = 120
    SAMPLE_DEFAULT    =   2
    SAMPLE_MIN        =   2
    SAMPLE_MAX        =  60
    MISSED            =   3
    OFFLINE_DEFAULT   = 120

    @@previous = 0
    @@grace_until = 0_i64

    def self.heartbeat_seconds : Int32
      clamp_heartbeat(Settings.int(HEARTBEAT_KEY))
    end

    def self.sample_seconds : Int32
      clamp_sample(Settings.int(SAMPLE_KEY))
    end

    def self.clamp_heartbeat(value : Int32?) : Int32
      (value || HEARTBEAT_DEFAULT).clamp(HEARTBEAT_MIN, HEARTBEAT_MAX)
    end

    def self.clamp_sample(value : Int32?) : Int32
      (value || SAMPLE_DEFAULT).clamp(SAMPLE_MIN, SAMPLE_MAX)
    end

    def self.heartbeat : Time::Span
      heartbeat_seconds.seconds
    end

    def self.sample : Time::Span
      sample_seconds.seconds
    end

    def self.dead_after(now : Int64 = Time.utc.to_unix) : Int64
      seconds = heartbeat_seconds
      seconds = {seconds, @@previous}.max if now < @@grace_until
      seconds.to_i64 * MISSED
    end

    def self.missed_after(heartbeat : Int32) : Time::Span
      (clamp_heartbeat(heartbeat) * MISSED).seconds
    end

    def self.changed(previous : Int32, now : Int64 = Time.utc.to_unix) : Nil
      @@previous = clamp_heartbeat(previous)
      @@grace_until = now + @@previous.to_i64 * MISSED
    end

    def self.reset! : Nil
      @@previous = 0
      @@grace_until = 0_i64
    end

    def self.offline_seconds : Int64
      threshold = Hotdish.db.reader.query_one?("SELECT threshold FROM alert_rules WHERE key = 'host_offline'", as: Float64?)
      (threshold || OFFLINE_DEFAULT.to_f).to_i64
    end

    def self.least_offline_seconds(heartbeat : Int32 = heartbeat_seconds) : Int64
      heartbeat.to_i64 * MISSED
    end

    def self.most_heartbeat_for(offline : Int64 = offline_seconds) : Int32
      (offline // MISSED).to_i32
    end

    def self.span_words(seconds : Int64) : String
      return "1 second" if seconds == 1
      return "#{seconds} seconds" if seconds < 120 || seconds % 60 != 0
      "#{seconds // 60} minutes"
    end
  end
end
