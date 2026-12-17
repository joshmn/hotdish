module Hotdish
  module VMs
    module Move
      class Links
        def links_for(host_id : Int64, source : HostTypes::MoveInfo?, target : HostTypes::MoveInfo?) : Array(String)
          links = [] of String
          if source && target && (theirs = target.tailscale) && source.tailscale
            links << theirs
          end
          stored = Hotdish.db.reader.query_one?("SELECT address FROM hosts WHERE id = ?", host_id, as: String?)
          publics = [] of String
          stored.try(&.strip.presence).try { |value| publics << value unless tailscale?(value) }
          target.try { |info| info.addresses.each { |value| publics << value unless tailscale?(value) } }
          publics.uniq.each { |value| links << value unless links.includes?(value) }
          links
        end

        def tailscale?(value : String) : Bool
          parsed = IPv4.parse?(value)
          !parsed.nil? && TAILSCALE.contains?(parsed)
        end

        def probe_link(name : String, source : Host, target : Host, links : Array(String)) : HostTypes::MoveTransfer
          keys = Move.issue_keys.call
          token = Random::Secure.urlsafe_base64(32)
          receive = HostTypes::MoveReceive.new(name, "probe", token, keys.receiver_keys, Move.port, Move.connect_seconds + 15, 0_i64)
          send = HostTypes::MoveSend.new(name, "probe", token, keys.sender_keys, links, Move.port, nil, Move.probe_seconds, Move.connect_seconds)
          result = Channel(HostTypes::MoveTransfer | Exception).new(1)
          spawn(name: "move-probe-#{name}") do
            outcome = begin
              target.move_receive(receive, Jobs::MemoryReporter.new)
            rescue error
              error
            end
            result.send(outcome)
          end
          sent = begin
            source.move_send(send, Jobs::MemoryReporter.new)
          rescue error : Host::Error
            landed = select
            when value = result.receive
              value
            when timeout(2.seconds)
              nil
            end
            raise Error.new(landed.message || "the connection test failed") if landed.is_a?(Exception) && !landed.message.to_s.includes?("didn't connect")
            raise Error.new(error.message || "the connection test failed")
          end
          landed = select
          when value = result.receive
            value
          when timeout((Move.connect_seconds + 30).seconds)
            raise Error.new("#{target.name} never said whether the test connection arrived")
          end
          raise Error.new(landed.message || "the connection test failed") if landed.is_a?(Exception)
          sent
        end
      end
    end
  end
end
