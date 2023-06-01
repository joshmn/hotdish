require "../atomic_flag"
require "json"
require "http/server"
require "../web/current"
require "../events"
require "./realtime"
require "./sink"
require "./connections"
require "./console_tail"
require "./liveness"

module Hotdish
  module Realtime
    class SocketSession
      include Connection

      TOPIC_PATTERN = /\A(?:(?:host|vm|job|console):[A-Za-z0-9._-]{1,128}|alerts)\z/
      MAX_TOPICS    =  256
      MAX_MESSAGE   = 4096

      getter web_session_id : Int64?
      getter topics = Set(String).new

      def initialize(@sink : Sink, @consoles : ConsoleTails, @hub : Events::Hub = Events.hub, @web_session_id : Int64? = nil, @ping_interval : Time::Span = 25.seconds, @alive : Proc(Bool) = ->{ true }, @check_interval : Time::Span = Liveness::INTERVAL)
        @subscription = @hub.subscribe
        @done = Channel(Nil).new
        @closed = AtomicFlag.new(false)
        @mutex = Mutex.new
      end

      def start : Nil
        Connections.add(self)
        spawn(name: "ws-writer") { write_loop }
        spawn(name: "ws-ping") { ping_loop }
      end

      def handle(raw : String) : Nil
        return if closed?
        return reply_error("", "message is over #{MAX_MESSAGE} bytes") if raw.bytesize > MAX_MESSAGE
        message = JSON.parse(raw).as_h
        op = message["op"]?.try(&.as_s?)
        topic = message["topic"]?.try(&.as_s?)
        case op
        when "subscribe"
          topic ? subscribe(topic) : reply_error("", "#{op} needs a topic")
        when "unsubscribe"
          topic ? unsubscribe(topic) : reply_error("", "#{op} needs a topic")
        when "ping"
          @sink.text({topic: "", type: "pong", data: {} of String => String}.to_json)
        else
          reply_error(topic || "", "unknown op, use subscribe, unsubscribe or ping")
        end
      rescue JSON::ParseException | TypeCastError
        reply_error("", "message isn't valid JSON")
      end

      def subscribe(topic : String) : Nil
        return reply_error(topic, "that isn't a topic you can subscribe to") unless TOPIC_PATTERN.matches?(topic)
        @mutex.synchronize do
          return if @topics.includes?(topic)
          return reply_error(topic, "too many topics, the limit is #{MAX_TOPICS}") if @topics.size >= MAX_TOPICS
          if topic.starts_with?("console:")
            begin
              @consoles.attach(topic.lchop("console:"), @subscription)
            rescue error
              return reply_error(topic, "couldn't read the console: #{error.message}")
            end
          else
            @hub.listen(@subscription, topic)
          end
          @topics << topic
        end
      end

      def unsubscribe(topic : String) : Nil
        @mutex.synchronize do
          return unless @topics.delete(topic)
          if topic.starts_with?("console:")
            @consoles.detach(topic.lchop("console:"), @subscription)
          else
            @hub.ignore(@subscription, topic)
          end
        end
      end

      def closed? : Bool
        @closed.get
      end

      def shutdown(reason : String) : Nil
        @sink.close(CloseCode::GOING_AWAY, reason)
        close
      end

      def close : Nil
        return unless @closed.compare_and_set(false, true).last
        Connections.remove(self)
        topics = @mutex.synchronize { @topics.to_a.tap { @topics.clear } }
        topics.each do |topic|
          @consoles.detach(topic.lchop("console:"), @subscription) if topic.starts_with?("console:")
        end
        @hub.unsubscribe(@subscription)
        @done.close
      end

      private def reply_error(topic : String, message : String) : Nil
        @sink.text({topic: topic, type: "error", data: {message: message}}.to_json)
      end

      private def write_loop : Nil
        while message = @subscription.channel.receive?
          break if @sink.closed?
          @sink.text(message)
        end
      rescue IO::Error
        nil
      ensure
        close
      end

      private def ping_loop : Nil
        tick = Math.min(@ping_interval, @check_interval)
        since_ping = Time::Span.zero
        since_check = Time::Span.zero
        loop do
          select
          when @done.receive?
            break
          when timeout(tick)
            break if closed? || @sink.closed?
            since_ping += tick
            since_check += tick
            if since_check >= @check_interval
              since_check = Time::Span.zero
              break shutdown("signed out") unless @alive.call
            end
            if since_ping >= @ping_interval
              since_ping = Time::Span.zero
              @sink.ping
            end
          end
        end
      rescue IO::Error
        nil
      end
    end

    module Socket
      def self.attach(socket : HTTP::WebSocket, consoles : ConsoleTails, user : Web::CurrentUser) : SocketSession
        sink = WebSocketSink.new(socket)
        session = SocketSession.new(sink, consoles, web_session_id: user.session_id, alive: Liveness.for(user.session_id, user.token_name))
        socket.on_message { |raw| session.handle(raw) }
        socket.on_close { |_code, _reason| session.close }
        session.start
        session
      end

      def self.reject(socket : HTTP::WebSocket, reason : String) : Nil
        socket.close(CloseCode::POLICY, reason)
      end
    end
  end
end
