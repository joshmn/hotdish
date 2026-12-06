require "json"
require "openssl"
require "socket"
require "digest/sha256"
require "crypto/subtle"
require "file_utils"
require "../host"

module Hotdish
  class LocalHost < Host
    module MoveWire
      Log = ::Log.for("move")

      CHUNK             = 1 << 20
      HEADER_LIMIT      = 4096
      PROBE_LIMIT       = 512_i64 << 20
      HANDSHAKE_TIMEOUT = 15.seconds
      CONNECT_TIMEOUT   = 5.seconds

      class_property listen_host : String = "0.0.0.0"
      class_property stall_timeout : Time::Span = 2.minutes
      class_property finish_timeout : Time::Span = 15.minutes

      class Failure < Host::Error
      end

      record Header, token : String, purpose : String, bytes : Int64, name : String? = nil do
        include JSON::Serializable
      end

      record Reply, ok : Bool, error : String? = nil, bytes : Int64? = nil, sha256 : String? = nil do
        include JSON::Serializable
      end

      @@active = {} of String => Receiver
      @@mutex = Mutex.new

      def self.receive(request : HostTypes::MoveReceive, path : String?, reporter : Jobs::Reporter, paths : Array(String) = [] of String) : HostTypes::MoveTransfer
        targets = if request.files.empty?
                    path ? [path] : [] of String
                  else
                    raise Failure.new("the panel listed #{request.files.size} files but this host was given #{paths.size} places to put them") unless paths.size == request.files.size
                    paths
                  end
        receiver = Receiver.new(request, targets, reporter)
        @@mutex.synchronize do
          if @@active.has_key?(request.vm_name)
            raise Failure.new("this host is already taking a copy of #{request.vm_name}")
          end
          @@active[request.vm_name] = receiver
        end
        begin
          receiver.run
        ensure
          @@mutex.synchronize { @@active.delete(request.vm_name) if @@active[request.vm_name]?.same?(receiver) }
        end
      end

      def self.abort(name : String) : Bool
        receiver = @@mutex.synchronize { @@active[name]? }
        return false unless receiver
        receiver.stop
        20.times do
          break unless @@mutex.synchronize { @@active.has_key?(name) }
          sleep 100.milliseconds
        end
        true
      end

      def self.receiving?(name : String) : Bool
        @@mutex.synchronize { @@active.has_key?(name) }
      end

      def self.send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
        context = with_files(request.keys) { |ca, cert, key| client_context(ca, cert, key) }
        ssl, address = connect(request, context, reporter)
        begin
          request.probe? ? send_probe(ssl, address, request, reporter) : send_disks(ssl, address, request, reporter)
        rescue error : IO::Error | OpenSSL::Error
          raise Failure.new("lost the connection to the other host at #{address} (#{error.message})")
        ensure
          ssl.close rescue nil
        end
      end

      def self.with_files(keys : HostTypes::MoveKeys, & : String, String, String -> T) : T forall T
        dir = File.join(Dir.tempdir, "hotdish-move-#{Random::Secure.hex(6)}")
        Dir.mkdir_p(dir)
        File.chmod(dir, 0o700)
        begin
          ca = File.join(dir, "ca.pem")
          cert = File.join(dir, "cert.pem")
          key = File.join(dir, "key.pem")
          File.write(ca, keys.ca, perm: 0o600)
          File.write(cert, keys.cert, perm: 0o600)
          File.write(key, keys.key, perm: 0o600)
          yield ca, cert, key
        ensure
          FileUtils.rm_rf(dir)
        end
      end

      def self.base(context : OpenSSL::SSL::Context) : Nil
        context.add_options(OpenSSL::SSL::Options.flags(ALL, NO_TLS_V1, NO_TLS_V1_1, NO_SESSION_RESUMPTION_ON_RENEGOTIATION, NO_RENEGOTIATION))
        context.add_modes(OpenSSL::SSL::Modes.flags(AUTO_RETRY, RELEASE_BUFFERS))
      end

      def self.server_context(ca : String, cert : String, key : String) : OpenSSL::SSL::Context::Server
        context = OpenSSL::SSL::Context::Server.insecure
        base(context)
        context.certificate_chain = cert
        context.private_key = key
        context.ca_certificates = ca
        context.verify_mode = OpenSSL::SSL::VerifyMode::PEER | OpenSSL::SSL::VerifyMode::FAIL_IF_NO_PEER_CERT
        context
      end

      def self.client_context(ca : String, cert : String, key : String) : OpenSSL::SSL::Context::Client
        context = OpenSSL::SSL::Context::Client.insecure
        base(context)
        context.verify_mode = OpenSSL::SSL::VerifyMode::PEER
        context.ca_certificates = ca
        context.certificate_chain = cert
        context.private_key = key
        context
      end

      def self.fingerprint(socket : OpenSSL::SSL::Socket) : String?
        socket.peer_certificate.try(&.digest("sha256").hexstring)
      end

      def self.same?(a : String?, b : String) : Bool
        return false unless a
        left = a.downcase
        right = b.downcase
        left.bytesize == right.bytesize && Crypto::Subtle.constant_time_compare(left, right)
      end

      def self.connect(request : HostTypes::MoveSend, context : OpenSSL::SSL::Context::Client, reporter : Jobs::Reporter) : {OpenSSL::SSL::Socket::Client, String}
        raise Failure.new("the panel didn't say where the other host is") if request.addresses.empty?
        deadline = Time.instant + request.connect_seconds.seconds
        errors = {} of String => String
        loop do
          request.addresses.each do |address|
            tcp = nil
            begin
              socket = TCPSocket.new(address, request.port, connect_timeout: CONNECT_TIMEOUT)
              tcp = socket
              socket.read_timeout = HANDSHAKE_TIMEOUT
              socket.write_timeout = HANDSHAKE_TIMEOUT
              ssl = OpenSSL::SSL::Socket::Client.new(socket, context: context, sync_close: true)
              unless same?(fingerprint(ssl), request.keys.peer)
                ssl.close rescue nil
                errors[address] = "it answered with a certificate that wasn't made for this move"
                next
              end
              socket.read_timeout = finish_timeout
              socket.write_timeout = stall_timeout
              return {ssl, address}
            rescue error : IO::Error | Socket::Error | OpenSSL::Error
              tcp.try { |open| open.close rescue nil }
              errors[address] = error.message || error.class.name
            end
          end
          reporter.check_cancelled!
          break if Time.instant >= deadline
          sleep 1.second
        end
        tried = errors.map { |address, reason| "#{address.includes?(':') ? "[#{address}]" : address}:#{request.port} (#{reason})" }
        raise Failure.new("couldn't reach the other host at #{tried.join(" or ")}")
      end

      def self.write_line(io : IO, value) : Nil
        io << value.to_json << '\n'
        io.flush
      end

      def self.read_line(io : IO) : String
        line = io.gets('\n', HEADER_LIMIT, chomp: true)
        raise Failure.new("the other host closed the connection") unless line
        line
      end

      def self.read_reply(io : IO) : Reply
        Reply.from_json(read_line(io))
      rescue error : JSON::ParseException | JSON::SerializableError
        raise Failure.new("the other host sent something unexpected: #{error.message}")
      end

      def self.write_chunk(io : IO, slice : Bytes) : Nil
        io.write_bytes(slice.size.to_u32, IO::ByteFormat::BigEndian)
        io.write(slice)
      end

      def self.zero?(slice : Bytes) : Bool
        words = slice.size // 8
        pointer = slice.to_unsafe.as(UInt64*)
        words.times { |index| return false unless pointer[index] == 0 }
        (words * 8...slice.size).each { |index| return false unless slice[index] == 0 }
        true
      end

      private def self.send_probe(ssl : OpenSSL::SSL::Socket::Client, address : String, request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
        write_line(ssl, Header.new(request.token, request.purpose, PROBE_LIMIT))
        reply = read_reply(ssl)
        raise Failure.new(reply.error || "the other host refused the test") unless reply.ok
        buffer = Bytes.new(CHUNK)
        digest = Digest::SHA256.new
        sent = 0_i64
        started = Time.instant
        limit = request.probe_seconds.clamp(1, 30).seconds
        while Time.instant - started < limit && sent + CHUNK <= PROBE_LIMIT
          write_chunk(ssl, buffer)
          digest.update(buffer)
          sent += CHUNK
          reporter.check_cancelled!
        end
        finish(ssl, address, sent, digest.hexfinal, started)
      end

      record Outgoing, name : String?, path : String, bytes : Int64

      private def self.outgoing(request : HostTypes::MoveSend) : Array(Outgoing)
        if request.files.empty?
          path = request.disk_path || raise Failure.new("the panel didn't say which disk to send")
          return [Outgoing.new(nil, path, -1_i64)]
        end
        request.files.map { |file| Outgoing.new(file.name, file.path, file.bytes) }
      end

      private def self.send_disks(ssl : OpenSSL::SSL::Socket::Client, address : String, request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
        entries = outgoing(request)
        files = entries.map { |entry| File.open(entry.path, "r") }
        begin
          sizes = files.map(&.size.to_i64)
          entries.each_with_index do |entry, index|
            if entry.bytes >= 0 && sizes[index] != entry.bytes
              raise Failure.new("#{File.basename(entry.path)} changed since the move was planned: it was #{entry.bytes} bytes and is #{sizes[index]} bytes now")
            end
          end
          total = sizes.sum(0_i64)
          label = entries.size > 1 ? "copying the disks" : "copying the disk"
          started = Time.instant
          done = 0_i64
          last = started
          results = [] of HostTypes::MoveFileTransfer
          buffer = Bytes.new(CHUNK)
          reporter.progress(label, bytes_done: 0_i64, bytes_total: total, rate: nil)
          entries.each_with_index do |entry, index|
            file = files[index]
            size = sizes[index]
            write_line(ssl, Header.new(request.token, request.purpose, size, entry.name))
            reply = read_reply(ssl)
            raise Failure.new(reply.error || "the other host refused the copy") unless reply.ok
            digest = Digest::SHA256.new
            sent = 0_i64
            while (count = file.read(buffer)) > 0
              slice = buffer[0, count]
              write_chunk(ssl, slice)
              digest.update(slice)
              sent += count
              done += count
              now = Time.instant
              if now - last >= 1.second
                last = now
                elapsed = (now - started).total_seconds
                reporter.progress(label, bytes_done: done, bytes_total: total, rate: elapsed > 0 ? (done / elapsed).to_i64 : nil)
                reporter.check_cancelled!
              end
            end
            raise Failure.new("#{entry.path} changed while it was being copied: read #{sent} bytes but the file is #{size} bytes") unless sent == size
            sha256 = digest.hexfinal
            ssl.write_bytes(0_u32, IO::ByteFormat::BigEndian)
            ssl.flush
            answer = read_reply(ssl)
            raise Failure.new(answer.error || "the other host didn't take the copy") unless answer.ok
            unless answer.bytes == sent && answer.sha256 == sha256
              raise Failure.new("the copy of #{File.basename(entry.path)} on the other host doesn't match: sent #{sent} bytes with sha256 #{sha256}, it got #{answer.bytes.inspect} bytes with sha256 #{answer.sha256.inspect}")
            end
            results << HostTypes::MoveFileTransfer.new(entry.name || File.basename(entry.path), sent, sha256)
          end
          reporter.progress(label, bytes_done: done, bytes_total: total, rate: nil)
          seconds = (Time.instant - started).total_seconds
          HostTypes::MoveTransfer.new(address, done, results.first.sha256, seconds, request.files.empty? ? [] of HostTypes::MoveFileTransfer : results)
        ensure
          files.each { |file| file.close rescue nil }
        end
      end

      private def self.finish(ssl : OpenSSL::SSL::Socket::Client, address : String, sent : Int64, sha256 : String, started : Time::Instant) : HostTypes::MoveTransfer
        ssl.write_bytes(0_u32, IO::ByteFormat::BigEndian)
        ssl.flush
        reply = read_reply(ssl)
        raise Failure.new(reply.error || "the other host didn't take the copy") unless reply.ok
        unless reply.bytes == sent && reply.sha256 == sha256
          raise Failure.new("the copy on the other host doesn't match: sent #{sent} bytes with sha256 #{sha256}, it got #{reply.bytes.inspect} bytes with sha256 #{reply.sha256.inspect}")
        end
        HostTypes::MoveTransfer.new(address, sent, sha256, (Time.instant - started).total_seconds)
      end

      class Receiver
        @server : TCPServer? = nil
        @socket : IO? = nil
        @stopped = Atomic(Bool).new(false)
        @connected = Atomic(Bool).new(false)

        def initialize(@request : HostTypes::MoveReceive, @paths : Array(String), @reporter : Jobs::Reporter)
        end

        def stop : Nil
          @stopped.set(true)
          @server.try { |server| server.close rescue nil }
          @socket.try { |socket| socket.close rescue nil }
        end

        def stopped? : Bool
          @stopped.get
        end

        def run : HostTypes::MoveTransfer
          context = MoveWire.with_files(@request.keys) { |ca, cert, key| MoveWire.server_context(ca, cert, key) }
          server = begin
            TCPServer.new(MoveWire.listen_host, @request.port)
          rescue error : Socket::BindError
            raise Failure.new("port #{@request.port} is already in use on this host, so it can't take the copy. another move to this host may still be running: #{error.message}")
          end
          @server = server
          done = Channel(Nil).new
          spawn(name: "move-receive-watch") { watch(server, done) }
          begin
            while tcp = accept(server)
              ssl, header = handshake(tcp, context) || next
              @connected.set(true)
              server.close rescue nil
              @socket = ssl
              return transfer(ssl, tcp, header)
            end
            raise Jobs::Cancelled.new if @reporter.cancelled?
            raise Failure.new("the copy was stopped") if stopped?
            raise Failure.new("the other host didn't connect within #{@request.wait_seconds} seconds")
          ensure
            done.close
            server.close rescue nil
            @socket.try { |socket| socket.close rescue nil }
          end
        end

        private def accept(server : TCPServer) : TCPSocket?
          server.accept?
        rescue IO::Error | Socket::Error
          nil
        end

        private def watch(server : TCPServer, done : Channel(Nil)) : Nil
          deadline = Time.instant + @request.wait_seconds.seconds
          loop do
            select
            when done.receive?
              return
            when timeout(250.milliseconds)
            end
            if @reporter.cancelled? || stopped?
              stop
              return
            end
            if !@connected.get && Time.instant >= deadline
              server.close rescue nil
            end
          end
        end

        private def handshake(tcp : TCPSocket, context : OpenSSL::SSL::Context::Server) : {OpenSSL::SSL::Socket::Server, Header}?
          tcp.read_timeout = HANDSHAKE_TIMEOUT
          tcp.write_timeout = HANDSHAKE_TIMEOUT
          peer = tcp.remote_address.address rescue "unknown"
          ssl = OpenSSL::SSL::Socket::Server.new(tcp, context, sync_close: true)
          unless MoveWire.same?(MoveWire.fingerprint(ssl), @request.keys.peer)
            Log.warn { "turned away #{peer}, its certificate wasn't made for this move" }
            ssl.close rescue nil
            return nil
          end
          header = Header.from_json(MoveWire.read_line(ssl))
          unless MoveWire.same?(header.token, @request.token) && header.purpose == @request.purpose
            Log.warn { "turned away #{peer}, it didn't have this move's token" }
            MoveWire.write_line(ssl, Reply.new(false, "that token isn't for this move")) rescue nil
            ssl.close rescue nil
            return nil
          end
          if problem = refusal(header)
            MoveWire.write_line(ssl, Reply.new(false, problem)) rescue nil
            ssl.close rescue nil
            raise Failure.new(problem)
          end
          {ssl, header}
        rescue error : OpenSSL::Error | IO::Error | Socket::Error | JSON::ParseException | JSON::SerializableError
          Log.warn { "a connection to the move listener failed: #{error.message}" }
          tcp.close rescue nil
          nil
        end

        private def refusal(header : Header, index : Int32 = 0) : String?
          if @request.probe?
            return "the test is bigger than the #{PROBE_LIMIT // (1 << 20)} MB limit" if header.bytes > PROBE_LIMIT
            return nil
          end
          if expected = @request.files[index]?
            return "the panel didn't expect #{header.name || "an unnamed file"} next, it expected #{expected.name}" unless header.name == expected.name
            return "#{expected.name} is #{header.bytes} bytes but the panel said #{expected.bytes}, so the copy was refused" unless header.bytes == expected.bytes
          elsif !@request.files.empty?
            return "the other host sent more files than the panel listed"
          elsif header.bytes != @request.expected_bytes
            return "the disk is #{header.bytes} bytes but the panel said #{@request.expected_bytes}, so the copy was refused"
          end
          nil
        end

        private def next_header(ssl : OpenSSL::SSL::Socket::Server, index : Int32) : Header
          header = begin
            Header.from_json(MoveWire.read_line(ssl))
          rescue error : JSON::ParseException | JSON::SerializableError
            raise Failure.new("the other host sent something unexpected: #{error.message}")
          end
          unless MoveWire.same?(header.token, @request.token) && header.purpose == @request.purpose
            MoveWire.write_line(ssl, Reply.new(false, "that token isn't for this move")) rescue nil
            raise Failure.new("the other host switched tokens partway through the copy")
          end
          if problem = refusal(header, index)
            MoveWire.write_line(ssl, Reply.new(false, problem)) rescue nil
            raise Failure.new(problem)
          end
          header
        end

        private def transfer(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, header : Header) : HostTypes::MoveTransfer
          peer = tcp.remote_address.address rescue "unknown"
          tcp.read_timeout = MoveWire.stall_timeout
          tcp.write_timeout = MoveWire.stall_timeout
          started = Time.instant
          count = @request.files.empty? ? 1 : @request.files.size
          results = [] of HostTypes::MoveFileTransfer
          total = 0_i64
          begin
            count.times do |index|
              current = index == 0 ? header : next_header(ssl, index)
              MoveWire.write_line(ssl, Reply.new(true))
              path = @paths[index]?
              received, sha256 = receive_file(ssl, current, path, peer)
              total += received
              results << HostTypes::MoveFileTransfer.new(current.name || path.try { |value| File.basename(value) } || "probe", received, sha256)
            end
          rescue error
            @paths.each { |path| File.delete?(path) }
            raise Jobs::Cancelled.new if @reporter.cancelled?
            raise Failure.new("the copy was stopped") if stopped?
            raise error if error.is_a?(Host::Error)
            raise Failure.new("the copy broke off: #{error.message}")
          end
          HostTypes::MoveTransfer.new(peer, total, results.first.sha256, (Time.instant - started).total_seconds, @request.files.empty? ? [] of HostTypes::MoveFileTransfer : results)
        end

        private def receive_file(ssl : OpenSSL::SSL::Socket::Server, header : Header, path : String?, peer : String) : {Int64, String}
          file = path.try { |value| File.open(value, "w", perm: 0o640) }
          @reporter.log("receiving #{header.name || "the disk"} from #{peer}") if file
          digest = Digest::SHA256.new
          received = 0_i64
          buffer = Bytes.new(CHUNK)
          begin
            loop do
              length = ssl.read_bytes(UInt32, IO::ByteFormat::BigEndian).to_i64
              break if length == 0
              raise Failure.new("the other host sent a chunk bigger than allowed") if length > CHUNK
              raise Failure.new("the other host sent more than it said it would") if received + length > header.bytes
              slice = buffer[0, length]
              ssl.read_fully(slice)
              digest.update(slice)
              received += length
              if output = file
                MoveWire.zero?(slice) ? output.seek(length, IO::Seek::Current) : output.write(slice)
              end
            end
            if !@request.probe? && received != header.bytes
              raise Failure.new("got #{received} of #{header.bytes} bytes before the other host stopped sending")
            end
            if output = file
              output.flush
              output.truncate(received)
              output.fsync
              output.close
            end
          rescue error
            file.try { |output| output.close rescue nil }
            raise error
          end
          sha256 = digest.hexfinal
          MoveWire.write_line(ssl, Reply.new(true, nil, received, sha256))
          @reporter.log("received #{received} bytes of #{header.name || "the disk"}, sha256 #{sha256}") if file
          {received, sha256}
        end
      end
    end
  end
end
