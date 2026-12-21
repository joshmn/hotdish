require "./destinations"
require "./hashing_writer"

module Hotdish
  module Backups
    class SpeedTests
      SIZES      = {1, 16, 64, 256}
      MIB        = 1024_i64 * 1024
      TIME_LIMIT = 10.minutes

      record Result, token : String, size_mib : Int32, started_at : Int64, transfer : HostTypes::TransferOptions,
        phase : String = "Uploading", upload : Int64? = nil, download : Int64? = nil, error : String? = nil, running : Bool = true

      private class Sample < IO
        def initialize(@remaining : Int64)
        end

        def read(slice : Bytes) : Int32
          size = {@remaining, slice.size, 256 * 1024}.min.to_i
          return 0 if size.zero?
          Random::Secure.random_bytes(slice[0, size])
          @remaining -= size
          size
        end

        def write(slice : Bytes) : Nil
          raise IO::Error.new("read-only speed test data")
        end
      end

      @lock = Mutex.new
      @results = {} of Int64 => Result
      @active : Int64?
      @cancelled = false

      def result(id : Int64) : Result?
        @lock.synchronize { @results[id]? }
      end

      def start(id : Int64, size_mib : Int32, actor : Audit::Actor) : Nil
        raise ValidationError.new("Choose a test size from the list.") unless SIZES.includes?(size_mib)
        target = Destinations.resolve(id)
        rates = {target.transfer.upload_kib, target.transfer.download_kib}
        seconds = rates.sum { |rate| rate > 0 ? size_mib * 1024.0 / rate : 0.0 }
        if seconds >= TIME_LIMIT.total_seconds
          raise ValidationError.new("The saved rate limits put this test over ten minutes. Choose a smaller file or adjust the limits.")
        end
        state = Result.new(Random::Secure.hex(16), size_mib, Time.utc.to_unix, target.transfer)
        @lock.synchronize do
          raise ValidationError.new("A speed test is already running on the panel. Wait for it to finish or cancel it first.") if @active
          @active = id
          @cancelled = false
          @results[id] = state
        end
        spawn(name: "backup-speed-test") { run(target, state, actor) }
      end

      def cancel(id : Int64, token : String) : Nil
        @lock.synchronize do
          raise ValidationError.new("That test has already finished.") unless @active == id && @results[id].token == token
          @cancelled = true
          @results[id] = @results[id].copy_with(phase: "Cancelling")
        end
      end

      private def run(target : HostTypes::BackupTarget, initial : Result, actor : Audit::Actor) : Nil
        final = initial
        begin
          final = measure(target, initial).copy_with(phase: "Complete")
        rescue Jobs::Cancelled
          final = initial.copy_with(phase: "Cancelled")
        rescue ex
          secrets = if bucket = target.s3
                      [bucket.access_key, bucket.secret_key]
                    else
                      [target.ssh.private_key]
                    end
          detail = Shell.redact(ex.message || "Transfer failed.", secrets)[0, 500]
          final = initial.copy_with(phase: "Failed", error: detail)
        ensure
          @lock.synchronize do
            @results[target.id] = final.copy_with(running: false)
            @active = nil
          end
        end
        Audit.record("backup.destination_speed_test", actor, target: "destination:#{target.id}",
          details: {size_mib: initial.size_mib, outcome: final.phase, upload_bytes_per_second: final.upload, download_bytes_per_second: final.download},
          result: final.error ? Audit::Result::Failed : Audit::Result::Ok)
      rescue ex
        Log.error(exception: ex) { "couldn't record the backup speed test" }
      end

      private def measure(target : HostTypes::BackupTarget, state : Result) : Result
        bytes = state.size_mib * MIB
        key = S3.join(Destinations.prefix([target]), "_hotdish", "speed-test-#{state.token}")
        client = Storage.new(target)
        deadline = Time.instant + TIME_LIMIT
        check = -> : Nil do
          raise Jobs::Cancelled.new if Runtime.stopping? || @lock.synchronize { @cancelled }
          raise Error.new("The speed test took over ten minutes. Try a smaller file.") if Time.instant > deadline
        end
        check.call
        begin
          started = Time.instant
          uploaded = client.upload_stream(key, Sample.new(bytes), bytes, check) { }
          state = state.copy_with(phase: "Downloading", upload: rate(bytes, started))
          raise Error.new("The test upload was incomplete.") unless uploaded.bytes == bytes
          check.call
          @lock.synchronize { @results[target.id] = state unless @cancelled }
          File.open(File::NULL, "w") do |sink|
            writer = HashingWriter.new(sink)
            started = Time.instant
            client.download_stream(key, writer, check) { }
            state = state.copy_with(phase: "Removing test file", download: rate(bytes, started))
            unless writer.bytes == bytes && writer.hexdigest == uploaded.sha256
              raise Error.new("The downloaded data didn't match the upload.")
            end
          end
          check.call
          @lock.synchronize { @results[target.id] = state unless @cancelled }
          state
        ensure
          begin
            client.delete(key)
          rescue ex
            raise Error.new("Couldn't confirm removal of #{target.key(key)}. #{ex.message}")
          end
        end
      end

      private def rate(bytes : Int64, started : Time::Instant) : Int64
        (bytes / {(Time.instant - started).total_seconds, 0.000001}.max).round.to_i64
      end
    end
  end
end
