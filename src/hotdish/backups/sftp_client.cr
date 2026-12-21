require "./child"
require "./hashing_writer"

module Hotdish
  module Backups
    class SftpClient
      HOST_KEY_FLAG = "--sftp-host-key-algorithms"
      @host_key_args : Array(String)?

      def self.validate(target : HostTypes::SftpTarget) : Nil
        raise ValidationError.new("Enter an SSH hostname and a port from 1 to 65535.") unless target.host.matches?(/\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/) && target.port.in?(1..65535)
        raise ValidationError.new("Enter the SSH username.") unless target.user.matches?(/\A[a-zA-Z0-9_][a-zA-Z0-9_.@-]*\z/)
        raise ValidationError.new("Enter the verified SSH host public key, including its type.") unless target.host_key.matches?(/\A(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)) [A-Za-z0-9+\/]+=*\z/)
        raise ValidationError.new("Enter an SSH private key.") unless target.private_key.starts_with?("-----BEGIN ") && target.private_key.includes?("PRIVATE KEY-----")
        validate_path(target.directory)
      end

      def self.validate_path(path : String) : Nil
        unless path.matches?(/\A[a-zA-Z0-9_\.\/-]+\z/) && path.rstrip('/').split('/').none? { |part| {"", ".", "..", ".zfs"}.includes?(part) }
          raise ValidationError.new("Use a relative folder name with letters, numbers, dots, dashes or underscores.")
        end
      end

      def initialize(@target : HostTypes::SftpTarget, @transfer : HostTypes::TransferOptions = HostTypes::TransferOptions.new)
        SftpClient.validate(@target)
      end

      private def remote(path : String) : String
        SftpClient.validate_path(path)
        raise Error.new("outside the backup folder") unless path.starts_with?("#{@target.directory}/")
        ":sftp:#{path}"
      end

      def check_rclone! : Nil
        host_key_args
      end

      private def host_key_args : Array(String)
        @host_key_args ||= begin
          help = Shell.run!("rclone", ["help", "backend", "sftp"], timeout: 10.seconds)
          if help.stdout.includes?(HOST_KEY_FLAG)
            type = @target.host_key.split(' ', 2).first
            [HOST_KEY_FLAG, type == "ssh-rsa" ? "rsa-sha2-512 rsa-sha2-256" : type]
          else
            [] of String
          end
        end
      rescue ex : Shell::Error
        if ex.result.exit_code == 127
          raise Error.new("couldn't start rclone on #{System.hostname}. Run sudo apt install rclone on that machine and try again.")
        end
        raise Error.new("couldn't check rclone's SFTP support: #{ex.message}")
      end

      private def transfer_error(error : Error) : Error
        return error unless error.message.to_s.includes?("knownhosts: key mismatch")
        message = "The SSH host key for #{@target.host} didn't match the saved key. Verify the fingerprint with your provider before changing it."
        if host_key_args.empty?
          message += " This version of rclone may pick a different key type. Upgrade to rclone 1.63 or later to request the saved type."
        end
        Error.new(message)
      end

      private def with_args(args : Array(String), &)
        key = File.tempfile("hotdish-key", ".pem")
        hosts = File.tempfile("hotdish-hosts", ".txt")
        key.puts(@target.private_key)
        key.flush
        hostname = @target.port == 22 ? @target.host : "[#{@target.host}]:#{@target.port}"
        hosts.puts("#{hostname} #{@target.host_key}")
        hosts.flush
        rate = args.first == "rcat" ? @transfer.upload_kib : @transfer.download_kib
        args += ["--bwlimit", "#{rate}K"] if rate > 0 && {"rcat", "cat"}.includes?(args.first)
        yield args + host_key_args + ["--sftp-concurrency", @transfer.requests.to_s, "--config", "/dev/null", "--sftp-host", @target.host, "--sftp-user", @target.user, "--sftp-port", @target.port.to_s, "--sftp-key-file", key.path, "--sftp-known-hosts-file", hosts.path, "--sftp-shell-type", "none", "--sftp-disable-hashcheck", "--retries", "1", "--timeout", "2m"]
      ensure
        key.try(&.close)
        key.try(&.delete)
        hosts.try(&.close)
        hosts.try(&.delete)
      end

      private def run(args : Array(String), missing : Bool = false) : String?
        result = with_args(args) { |full| Shell.run("rclone", full, timeout: 3.minutes) }
        return result.stdout if result.success?
        return if missing && {3, 4}.includes?(result.exit_code)
        raise transfer_error(Error.new("rclone #{args.first} failed: #{result.stderr.strip[0, 500]}"))
      end

      def head(key : String) : Int64?
        text = run(["lsjson", "--stat", remote(key)], missing: true) || return
        entry = JSON.parse(text)
        raise Error.new("expected a file at #{key}") if entry["IsDir"].as_bool
        entry["Size"].as_i64
      end

      def get(key : String, limit : Int64 = 16_i64 * 1024 * 1024) : String
        size = head(key) || raise Error.new("no file at #{key}")
        raise Error.new("#{key} exceeds the read limit") if size > limit
        body = run(["cat", "--count", limit.to_s, remote(key)]) || raise Error.new("missing file at #{key}")
        raise Error.new("unexpected size for #{key}") unless size == body.bytesize
        body
      end

      def list(prefix : String) : Array(String)
        names = run(["lsf", "--files-only", remote(prefix)], missing: true)
        names ? names.lines.map { |file| prefix + file } : [] of String
      end

      def delete(key : String) : Nil
        run(["deletefile", remote(key)], missing: true)
      end

      def delete_prefix(prefix : String) : Int32
        raise Error.new("invalid backup folder") unless Naming.valid_prefix?(prefix)
        run(["purge", remote(prefix)], missing: true) ? 1 : 0
      end

      def put(key : String, body : String) : Nil
        upload_stream(key, IO::Memory.new(body)) { }
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : S3::Upload
        partial = "#{key}.#{Random::Secure.hex(8)}.partial"
        upload = with_args(["rcat", remote(partial)]) do |args|
          child = Child.new("rclone", "rclone", args, Process::Redirect::Pipe, Process::Redirect::Close)
          with_cancellation(child, cancel) do
            writer = HashingWriter.new(child.process.input)
            pump(io, writer, cancel) { |sent| progress.call(sent) }
            child.process.input.close
            if failure = child.failure
              raise transfer_error(failure)
            end
            S3::Upload.new(writer.bytes, writer.hexdigest, 1)
          end
        end
        cancel.try(&.call)
        before_complete.try(&.call)
        raise Error.new("wrong size for the upload of #{key}") unless head(partial) == upload.bytes
        run(["moveto", remote(partial), remote(key)])
        upload
      rescue ex
        if partial
          delete(partial) rescue nil
        end
        raise ex
      end

      def download_stream(key : String, io : IO, cancel : Proc(Nil)? = nil, offset : Int64 = 0_i64, count : Int64? = nil, & : Int64, Int64? ->) : Int64
        total = count || head(key) || raise Error.new("no file at #{key}")
        with_args(["cat", "--offset", offset.to_s, "--count", total.to_s, remote(key)]) do |args|
          child = Child.new("rclone", "rclone", args, Process::Redirect::Close, Process::Redirect::Pipe)
          with_cancellation(child, cancel) do
            done = pump(child.output, io, cancel) { |bytes| yield bytes, total }
            if failure = child.failure
              raise transfer_error(failure)
            end
            raise Error.new("incomplete download of #{key}") unless done == total
            done
          end
        end
      end

      private def with_cancellation(child : Child, cancel : Proc(Nil)?, &)
        finished = Channel(Nil).new
        interrupted = nil.as(::Exception?)
        if cancel
          spawn(name: "sftp-cancellation") do
            loop do
              select
              when finished.receive?
                break
              when timeout(250.milliseconds)
                cancel.call
              end
            end
          rescue ex
            interrupted = ex
            child.terminate
          end
        end
        yield
      rescue error
        if reason = interrupted
          raise reason
        end
        raise error
      ensure
        finished.try(&.close)
        child.terminate
        child.close
      end

      private def pump(input : IO, output : IO, cancel : Proc(Nil)?, & : Int64 ->) : Int64
        done = 0_i64
        buffer = Bytes.new(256 * 1024)
        while (n = input.read(buffer)) > 0
          cancel.try(&.call)
          output.write(buffer[0, n])
          done += n
          yield done
        end
        done
      end
    end
  end
end
