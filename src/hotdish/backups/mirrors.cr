require "./storage"

module Hotdish
  module Backups
    class Mirrors
      alias Outcome = S3::Upload | ::Exception
      getter stores : Array(Storage)
      @failed = Set(Int64).new
      @unavailable = Set(Int64).new

      def initialize(targets : Array(HostTypes::BackupTarget), @reporter : Jobs::Reporter)
        @stores = targets.map { |target| Storage.new(target) }
        raise Error.new("no backup destinations") if @stores.empty?
        @stores.each do |store|
          store.client.as?(SftpClient).try(&.check_rclone!)
        rescue ex : Error
          @unavailable << store.target.id
          failed(store, ex)
        end
      end

      def copies : Array(HostTypes::BackupCopy)
        stores.map { |store| HostTypes::BackupCopy.new(store.target.id, !@failed.includes?(store.target.id)) }
      end

      private def active : Array(Storage)
        stores.reject { |store| @failed.includes?(store.target.id) }
      end

      private def failed(store : Storage, error : ::Exception) : Nil
        @failed << store.target.id
        @reporter.log("couldn't save the copy on #{store.target.name}: #{error.message}")
        raise error if @failed.size == stores.size
      end

      def put(key : String, body : String) : Nil
        active.each do |store|
          store.put(key, body)
        rescue ex
          failed(store, ex)
        end
      end

      def verify(key : String, size : Int64) : Nil
        active.each do |store|
          actual = store.head(key)
          raise Error.new("uploaded #{size} bytes but #{store.target.name} lists #{actual.inspect}") unless actual == size
        rescue ex
          failed(store, ex)
        end
      end

      def head(key : String) : Int64?
        sizes = active.map(&.head(key)).uniq!
        sizes.first? if sizes.size == 1
      end

      def discard(prefix : String, all : Bool = false) : Nil
        stores.each do |store|
          next if @unavailable.includes?(store.target.id)
          next unless all || @failed.includes?(store.target.id)
          store.delete_prefix(prefix)
        rescue ex
          @reporter.log("couldn't delete the partial upload under #{prefix}: #{ex.message}")
        end
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : S3::Upload
        destinations = active
        return destinations.first.upload_stream(key, io, size_hint, cancel, before_complete, &progress) if destinations.size == 1
        outputs = [] of IO::FileDescriptor
        results = Channel({Storage, Outcome}).new(destinations.size)
        complete = false
        check = -> { raise Error.new("the backup stream stopped early") unless complete; nil }
        destinations.each do |store|
          reader, writer = IO.pipe
          outputs << writer
          spawn do
            result = store.upload_stream(key, reader, size_hint, cancel, check) { }
            results.send({store, result})
          rescue ex
            results.send({store, ex})
          ensure
            reader.close
          end
        end
        sent = 0_i64
        buffer = Bytes.new(256 * 1024)
        outcomes = [] of {Storage, Outcome}
        begin
          while (n = io.read(buffer)) > 0
            cancel.try(&.call)
            outputs.reject! do |writer|
              writer.write(buffer[0, n])
              false
            rescue IO::Error
              writer.close rescue nil
              true
            end
            break if outputs.empty?
            sent += n
            progress.call(sent)
          end
          unless outputs.empty?
            before_complete.try(&.call)
            complete = true
          end
        ensure
          outputs.each { |writer| writer.close rescue nil }
          destinations.size.times { outcomes << results.receive }
        end
        cancel.try(&.call)
        finish(outcomes, sent)
      end

      private def finish(outcomes : Array({Storage, Outcome}), sent : Int64) : S3::Upload
        uploaded = nil.as(S3::Upload?)
        outcomes.each do |store, outcome|
          if outcome.is_a?(::Exception)
            failed(store, outcome)
          elsif outcome.bytes != sent || (uploaded && uploaded.sha256 != outcome.sha256)
            failed(store, Error.new("the uploaded data didn't match the stream"))
          else
            uploaded = outcome
          end
        end
        uploaded || raise Error.new("no backup copies finished")
      end
    end
  end
end
