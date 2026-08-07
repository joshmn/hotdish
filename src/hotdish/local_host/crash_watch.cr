require "../host"
require "../runtime"
require "./virsh"

module Hotdish
  class LocalHost < Host
    class CrashWatch
      Log = ::Log.for("local_host.crashes")

      record Crash, at : Int64, kind : String

      EVENT = /event '(lifecycle|watchdog)' for domain '([^']+)': (.+)\z/

      property command : String = "virsh"
      property args : Array(String) = ["-c", Virsh::CONNECT_URI, "event", "--all", "--loop", "--timestamp"]
      property retry : Time::Span = 10.seconds
      property clock : Proc(Int64) = -> { Time.utc.to_unix }

      @crashes = {} of String => Crash
      @mutex = Mutex.new
      @started = Atomic(Bool).new(false)

      def self.parse(line : String) : {String, String}?
        match = EVENT.match(line.strip) || return
        name, detail = match[2], match[3].strip
        case match[1]
        when "watchdog"
          {name, "watchdog"}
        else
          detail.starts_with?("Crashed") ? {name, "panic"} : nil
        end
      end

      def observe(line : String) : Nil
        found = CrashWatch.parse(line) || return
        name, kind = found
        crash = Crash.new(clock.call, kind)
        @mutex.synchronize { @crashes[name] = crash }
        Log.warn { "#{name} #{kind == "panic" ? "crashed" : "was reset by its watchdog"}" }
      end

      def latest(name : String) : Crash?
        @mutex.synchronize { @crashes[name]? }
      end

      def start : Nil
        return if @started.swap(true)
        spawn(name: "local-host-crash-watch") { run }
      end

      private def run : Nil
        until Runtime.stopping?
          begin
            follow
          rescue error
            Log.warn { "watching libvirt events failed, trying again: #{error.message}" }
          end
          sleep retry unless Runtime.stopping?
        end
      end

      private def follow : Nil
        process = Process.new(command, args, env: Virsh::ENVIRONMENT, output: Process::Redirect::Pipe, error: Process::Redirect::Close)
        begin
          while line = process.output.gets
            observe(line)
            break if Runtime.stopping?
          end
        ensure
          process.terminate rescue nil
          process.wait rescue nil
        end
      end
    end

    getter crash_watch : CrashWatch = CrashWatch.new

    def with_crashes(stats : Array(HostTypes::DomainStats)) : Array(HostTypes::DomainStats)
      stats.map do |entry|
        crash = crash_watch.latest(entry.name)
        crash ? entry.copy_with(crash_at: crash.at, crash_kind: crash.kind) : entry
      end
    end
  end
end
