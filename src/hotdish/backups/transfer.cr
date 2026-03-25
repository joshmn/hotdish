require "./backups"
require "./child"
require "./hashing_writer"

module Hotdish
  module Backups
    module Transfer
      record Uploaded, upload : S3::Upload, source_bytes : Int64
      record Downloaded, bytes : Int64, sha256 : String

      def self.upload_file(client : S3::Client, source : String, key : String, recipient : String, reporter : Jobs::Reporter, phase : String = "upload") : Uploaded
        file = File.open(source)
        total = file.size
        zstd = Child.new("zstd", Tools.zstd, ["-T0", "-c", "-q"], file, Process::Redirect::Pipe)
        age = begin
          Child.new("age", Tools.age, ["-r", recipient], zstd.process.output, Process::Redirect::Pipe)
        rescue ex
          zstd.terminate
          zstd.close
          file.close
          raise ex
        end
        zstd.process.output.close
        finished = false
        uploaded = Atomic(Int64).new(0)
        spawn(name: "transfer-watch") do
          started = Time.instant
          tick = 0
          until finished
            sleep 250.milliseconds
            tick += 1
            if reporter.cancelled?
              zstd.terminate
              age.terminate
              break
            end
            next unless tick % 4 == 0
            elapsed = (Time.instant - started).total_seconds
            sent = uploaded.get
            rate = elapsed > 0 ? (sent / elapsed).to_i64 : nil
            read = {file.pos, total}.min
            reporter.progress(phase, bytes_done: read, bytes_total: total, rate: rate)
          end
        end
        begin
          upload = client.upload_stream(
            key,
            age.process.output,
            size_hint: total,
            cancel: -> { reporter.check_cancelled! },
            before_complete: -> { check!(age, zstd) }
          ) { |sent| uploaded.set(sent) }
          reporter.progress(phase, bytes_done: total, bytes_total: total, rate: nil)
          Uploaded.new(upload, total)
        rescue ex
          sleep 50.milliseconds
          failure = genuine_failure(age, zstd)
          zstd.terminate
          age.terminate
          raise Jobs::Cancelled.new if reporter.cancelled?
          raise failure if failure && !ex.is_a?(Jobs::Cancelled)
          raise ex
        ensure
          finished = true
          zstd.terminate
          age.terminate
          zstd.close
          age.close
          file.close
        end
      end

      def self.download_file(client : S3::Client | S3::UrlReader, key : String, destination : String, identity_file : String, reporter : Jobs::Reporter, phase : String = "download") : Downloaded
        output = File.open(destination, "w", perm: 0o640)
        age = begin
          Child.new("age", Tools.age, ["-d", "-i", identity_file], Process::Redirect::Pipe, Process::Redirect::Pipe)
        rescue ex
          output.close
          raise ex
        end
        zstd = begin
          Child.new("zstd", Tools.zstd, ["-d", "-c", "-q"], age.process.output, output)
        rescue ex
          age.terminate
          age.close
          output.close
          raise ex
        end
        age.process.output.close
        writer = HashingWriter.new(age.process.input)
        started = Time.instant
        last_report = Time.instant - 1.second
        begin
          client.download_stream(key, writer, -> { reporter.check_cancelled! }) do |done, total|
            now = Time.instant
            if now - last_report >= 1.second
              last_report = now
              elapsed = (now - started).total_seconds
              reporter.progress(phase, bytes_done: done, bytes_total: total, rate: elapsed > 0 ? (done / elapsed).to_i64 : nil)
            end
          end
          age.process.input.close
          check!(age, zstd)
          Downloaded.new(writer.bytes, writer.hexdigest)
        rescue ex
          sleep 50.milliseconds
          failure = genuine_failure(age, zstd)
          age.terminate
          zstd.terminate
          raise Jobs::Cancelled.new if reporter.cancelled?
          raise failure if failure && !ex.is_a?(Jobs::Cancelled)
          raise ex
        ensure
          age.terminate
          zstd.terminate
          age.close
          zstd.close
          output.close
        end
      end

      private def self.check!(*children : Child) : Nil
        children.each do |child|
          failure = child.failure
          raise failure if failure
        end
      end

      private def self.genuine_failure(*children : Child) : Error?
        children.each do |child|
          failure = child.genuine_failure
          return failure if failure
        end
        nil
      end
    end
  end
end
