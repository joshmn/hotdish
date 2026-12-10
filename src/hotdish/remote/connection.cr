require "../host"
require "./remote"
require "./protocol"
require "./transport"

module Hotdish
  module Remote
    class Connection
      class Dropped
      end

      class CallLost < Exception
      end

      alias Outcome = Protocol::Response | Protocol::ErrorFrame | Dropped

      class_property await_poll : Time::Span = 30.seconds

      getter agent_version : String = ""
      getter name : String
      property given_up : Proc(Bool) = -> { false }
      getter? forgotten : Bool = false

      @transport : Transport? = nil
      @pending = {} of String => Channel(Outcome)
      @mutex = Mutex.new

      def initialize(@name : String)
      end

      def attach(transport : Transport, version : String = "") : Nil
        previous = nil
        @mutex.synchronize do
          previous = @transport
          @transport = transport
          @agent_version = version unless version.empty?
        end
        previous.try { |old| old.close unless old.same?(transport) }
        fail_pending
      end

      def detach(transport : Transport) : Nil
        changed = false
        @mutex.synchronize do
          if @transport.same?(transport)
            @transport = nil
            changed = true
          end
        end
        fail_pending if changed
      end

      def disconnect : Nil
        @forgotten = true
        transport = @mutex.synchronize { @transport.tap { @transport = nil } }
        transport.try(&.close)
        fail_pending
      end

      def online? : Bool
        @mutex.synchronize { @transport.try { |transport| !transport.closed? } || false }
      end

      def complete(frame : Protocol::Response | Protocol::ErrorFrame) : Nil
        id = frame.id
        return unless id
        waiter = @mutex.synchronize { @pending[id]? }
        return unless waiter
        select
        when waiter.send(frame)
        else
        end
      end

      private def fail_pending : Nil
        waiters = @mutex.synchronize { @pending.values }
        waiters.each do |waiter|
          select
          when waiter.send(Dropped.new)
          else
          end
        end
      end

      private def abandoned? : Bool
        forgotten? || given_up.call
      end

      def request(method : String, params : JSON::Any, timeout : Time::Span = Protocol.timeout(method), id : String = Random::Secure.hex(8)) : JSON::Any
        raise Host::AgentUnavailable.new("#{name} was removed from the panel") if forgotten?
        raise Host::AgentUnavailable.new("#{name} isn't connected") unless online?
        frame = Protocol::Request.new(id, method, params).to_json
        waiter = Channel(Outcome).new(1)
        @mutex.synchronize { @pending[id] = waiter }
        deadline = Time.instant + timeout
        sent = false
        begin
          loop do
            remaining = deadline - Time.instant
            raise Host::AgentUnavailable.new("#{name} didn't answer #{method} before it timed out") if remaining <= Time::Span.zero
            raise Host::AgentUnavailable.new("giving up on #{method}, #{name} was removed or has been offline too long") if abandoned?
            unless sent
              transport = @mutex.synchronize { @transport }
              unless transport
                wait_for_reconnect(deadline, method)
                next
              end
              begin
                transport.send(frame)
                sent = true
              rescue Transport::Closed
                wait_for_reconnect(deadline, method)
                next
              end
            end
            select
            when outcome = waiter.receive
              case outcome
              when Protocol::Response
                return outcome.result
              when Protocol::ErrorFrame
                raise translate(outcome)
              else
                sent = false
                wait_for_reconnect(deadline, method)
              end
            when timeout({remaining, 1.second}.min)
            end
          end
        ensure
          @mutex.synchronize { @pending.delete(id) }
        end
      end

      private def wait_for_reconnect(deadline : Time::Instant, method : String) : Nil
        until online?
          raise Host::AgentUnavailable.new("#{name} disconnected during #{method}") if Time.instant >= deadline || abandoned?
          sleep 100.milliseconds
        end
      end

      private def translate(frame : Protocol::ErrorFrame) : Exception
        case frame.code
        when "not_found"         then Host::NotFound.new(frame.message)
        when "agent_unavailable" then Host::AgentUnavailable.new(frame.message)
        when "cancelled"         then Jobs::Cancelled.new
        else                          Host::Error.new(frame.message)
        end
      end

      def call(method : String, params, type : T.class, timeout : Time::Span = Protocol.timeout(method), id : String = Random::Secure.hex(8)) : T forall T
        result = request(method, JSON.parse(params.to_json), timeout, id)
        {% if T == Nil %}
          nil
        {% else %}
          T.from_json(result.to_json)
        {% end %}
      rescue error : JSON::SerializableError | JSON::ParseException
        raise Host::Error.new("#{name} sent back a #{method} result the panel can't read: #{error.message}")
      end

      def call_state(id : String) : Protocol::CallState
        call("call_status", Protocol::Params::CallStatus.new(id: id), Protocol::CallState)
      rescue error : Host::Error
        raise CallLost.new("#{@name} runs an older agent that can't report on work it started before the panel restarted") if error.message.to_s.includes?("unknown method")
        raise error
      end

      def await_call(id : String, method : String, timeout : Time::Span = Protocol.timeout(method)) : JSON::Any
        waiter = Channel(Outcome).new(1)
        @mutex.synchronize { @pending[id] = waiter }
        deadline = Time.instant + timeout
        begin
          loop do
            raise Host::Error.new("#{@name} took too long to finish #{method}") if Time.instant > deadline
            raise Host::AgentUnavailable.new("giving up on #{method}, #{@name} was removed or has been offline too long") if abandoned?
            wait_for_reconnect(deadline, method)
            state = call_state(id)
            case state.state
            when "done"
              return settle_stored(state.response, method)
            when "running"
              select
              when outcome = waiter.receive
                case outcome
                when Protocol::Response
                  return outcome.result
                when Protocol::ErrorFrame
                  raise settle_error(outcome, method)
                end
              when timeout({deadline - Time.instant, Connection.await_poll}.min.clamp(Time::Span.zero, Connection.await_poll))
              end
            else
              raise CallLost.new("#{@name} has no record of the #{method} it was running, so it probably restarted too")
            end
          end
        ensure
          @mutex.synchronize { @pending.delete(id) }
        end
      end

      private def settle_stored(text : String?, method : String) : JSON::Any
        frame = begin
          text.try { |raw| Protocol.parse(raw) }
        rescue ProtocolError
          nil
        end
        case frame
        when Protocol::Response   then frame.result
        when Protocol::ErrorFrame then raise settle_error(frame, method)
        else                           raise CallLost.new("#{@name} stored an answer for #{method} that the panel can't read")
        end
      end

      private def settle_error(frame : Protocol::ErrorFrame, method : String) : Exception
        return CallLost.new("#{@name} restarted during #{method}, so the work stopped partway") if frame.code == Protocol::AGENT_RESTARTED
        translate(frame)
      end
    end
  end
end
