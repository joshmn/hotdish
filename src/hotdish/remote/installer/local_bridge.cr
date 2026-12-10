require "file_utils"
require "../../shell"
require "./network"
require "./probe"

module Hotdish
  module Remote
    class Installer
      class LocalBridge
        NET_DIR = "/sys/class/net"

        property settle : Time::Span = (Network::APPLY_DELAY + 3).seconds
        property interval : Time::Span = 5.seconds
        property limit : Time::Span = 150.seconds
        property net_dir : String = NET_DIR
        property stage_root : String = Dir.tempdir

        def initialize(@out : IO = STDERR)
        end

        def existing : Array(String)
          return [] of String unless Dir.exists?(net_dir)
          Dir.children(net_dir).select { |name| Dir.exists?(File.join(net_dir, name, "bridge")) }.reject(&.matches?(Probe::IGNORED_BRIDGES)).sort
        end

        def run : String
          if found = existing.first?
            say("this host already has the bridge #{found}, using it")
            return found
          end
          nic = Network.default_nic(capture("ip", ["-j", "route", "show", "default"]))
          say("the network card carrying the internet connection is #{nic}")
          state = Network.read(nic, capture("sh", ["-c", Network::ReadScript.build(nic)]))
          say("#{state.describe}, its hardware address is #{state.mac}")
          stage = File.join(stage_root, "hotdish-bridge-#{Random::Secure.hex(8)}")
          Dir.mkdir(stage, 0o700)
          begin
            schedule(state, stage)
          ensure
            FileUtils.rm_rf(stage)
          end
          wait(state)
          stopped = Shell.run("sh", ["-c", Network::StopRollbackScript.build], timeout: 30.seconds)
          unless stopped.success?
            raise Failure.new("the bridge works, but the automatic undo couldn't be cancelled, so the old network comes back within 3 minutes. Check your provider's console, then run the command again")
          end
          say("the network now runs on #{Network::BRIDGE_NAME}, and the old files are kept in /etc/netplan")
          Network::BRIDGE_NAME
        end

        def schedule(state : Network::State, stage : String) : Nil
          timestamp = Time.utc.to_unix
          write(stage, "bridge.yaml", Network::Netplan.build(state))
          write(stage, "rollback.sh", Network::RollbackScript.build(state, timestamp))
          write(stage, "apply.sh", Network::ApplyScript.build(state, timestamp, stage))
          write(stage, "cloud-init.cfg", Network::CLOUD_INIT_CONTENT)
          say("moving the network onto #{Network::BRIDGE_NAME}. the connection drops for a few seconds, and everything goes back by itself in #{Network::ROLLBACK_SECONDS} seconds if the bridge doesn't work")
          result = Shell.run("sh", [File.join(stage, "apply.sh")], timeout: 60.seconds)
          unless result.success? || result.stdout.includes?(Network::SCHEDULED_MARKER)
            detail = result.stderr.strip.lines.last(3).join(" ").presence || "exit code #{result.exit_code}"
            raise Failure.new("couldn't get the network change ready, so nothing was changed: #{detail}")
          end
        end

        def wait(state : Network::State) : Nil
          sleep settle
          deadline = Time.instant + limit
          problem = nil
          loop do
            result = Shell.run("sh", ["-c", Network::VerifyScript.build(state.nic)], timeout: 25.seconds)
            if result.success?
              problem = Network.verify(state, result.stdout)
              return if problem.nil?
            end
            break if Time.instant >= deadline
            sleep interval
          end
          raise Failure.new("the bridge didn't come up right#{problem ? " (#{problem})" : ""}. the old network comes back by itself within 3 minutes. wait for that, then run the command again or create the bridge yourself")
        end

        private def write(stage : String, name : String, content : String) : Nil
          File.write(File.join(stage, name), content, perm: 0o600)
        end

        private def capture(command : String, args : Array(String)) : String
          result = Shell.run(command, args, timeout: 30.seconds)
          raise Failure.new("couldn't read the network settings: #{result.stderr.strip.presence || "exit code #{result.exit_code}"}") unless result.success?
          result.stdout
        end

        private def say(line : String) : Nil
          @out.puts("hotdish: #{line}")
          @out.flush
        rescue IO::Error
        end
      end
    end
  end
end
