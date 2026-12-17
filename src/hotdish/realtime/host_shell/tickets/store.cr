module Hotdish
  module Realtime
    module HostShell
      module Tickets
        class Store
          @entries = {} of String => Entry
          @mutex = Mutex.new

          def issue(session_id : Int64, host_id : Int64, clock : Clock = Realtime.clock) : String
            ticket = Random::Secure.urlsafe_base64(24)
            now = clock.call
            @mutex.synchronize do
              @entries.reject! { |_key, entry| entry.expires < now }
              @entries[ticket] = Entry.new(session_id, host_id, now + TTL)
            end
            ticket
          end

          def claim(ticket : String, session_id : Int64?, host_id : Int64, clock : Clock = Realtime.clock) : Bool
            return false if ticket.empty? || session_id.nil?
            entry = @mutex.synchronize { @entries.delete(ticket) }
            return false unless entry
            entry.session_id == session_id && entry.host_id == host_id && entry.expires >= clock.call
          end

          def size : Int32
            @mutex.synchronize { @entries.size }
          end

          def reset! : Nil
            @mutex.synchronize { @entries.clear }
          end
        end
      end
    end
  end
end
