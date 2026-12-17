module Hotdish
  class LocalHost < Host
    class ImportCopy
      def initialize(@host : LocalHost)
      end

      def copy_disk(name : String, disk : HostTypes::ImportDiskSpec, speed : Int32, reporter : Jobs::Reporter) : Nil
        Shell.run!("qemu-img", ["create", "-f", "qcow2", disk.path, disk.bytes.to_s], timeout: Virsh::DEFAULT_TIMEOUT)
        args = ["blockcopy", name, disk.target, "--dest", disk.path, "--format", "qcow2", "--reuse-external", "--transient-job"]
        args += ["--bandwidth", speed.to_s] if speed > 0
        started = Virsh.run(args, timeout: Virsh::DEFAULT_TIMEOUT)
        unless started.success?
          File.delete?(disk.path)
          raise Virsh.failure(started)
        end
        begin
          follow_copy(name, disk, reporter)
        rescue error
          Virsh.run(["blockjob", name, disk.target, "--abort"], timeout: Virsh::QUICK)
          File.delete?(disk.path)
          raise error
        end
      end

      private def follow_copy(name : String, disk : HostTypes::ImportDiskSpec, reporter : Jobs::Reporter) : Nil
        label = "copying #{disk.target} while #{name} keeps running"
        started = Time.instant
        tenths = 0
        pivots = 0
        loop do
          reporter.check_cancelled!
          raise Error.new("Hot Dish is shutting down") if Runtime.stopping?
          raise Error.new("copying #{disk.target} of #{name} didn't finish in #{@host.import_copy_timeout.total_hours.to_i} hours") if Time.instant - started >= @host.import_copy_timeout
          polled = Virsh.run(["blockjob", name, disk.target, "--raw"], timeout: Virsh::QUICK)
          text = polled.stdout + polled.stderr
          raise Error.new("the copy of #{disk.target} on #{name} stopped before it finished") if Parsers::BlockJob.none?(text)
          ready, tenths = report_copy(text, label, disk.target, started, tenths, reporter)
          if ready
            reporter.log("#{disk.target} is copied, switching #{name} over to the copy") if pivots.zero?
            pivot = Virsh.run(["blockjob", name, disk.target, "--pivot"], timeout: Virsh::DEFAULT_TIMEOUT)
            return if pivot.success?
            pivots += 1
            raise Virsh.failure(pivot) unless PIVOT_RETRY_PATTERN.matches?(pivot.stderr) && pivots < PIVOT_RETRIES
          end
          sleep @host.import_poll_interval
        end
      end

      private def report_copy(text : String, label : String, target : String, started : Time::Instant, tenths : Int32, reporter : Jobs::Reporter) : {Bool, Int32}
        if counts = Parsers::BlockJob.bytes(text)
          done, total = counts
          elapsed = (Time.instant - started).total_seconds
          reporter.progress(label, bytes_done: done, bytes_total: total, rate: elapsed >= 1 ? (done / elapsed).to_i64 : nil)
          {total > 0 && done >= total, note_copy(target, done, total, tenths, reporter)}
        elsif percent = Parsers::BlockJob.percent(text)
          reporter.progress(label, percent.to_f)
          {percent >= 100, tenths}
        else
          {false, tenths}
        end
      end

      private def note_copy(target : String, done : Int64, total : Int64, tenths : Int32, reporter : Jobs::Reporter) : Int32
        return tenths unless total > 0
        reached = (done * 10 // total).clamp(0, 10).to_i
        return tenths unless reached > tenths && reached < 10
        reporter.log("#{target}: #{reached * 10}% copied, #{gib(done)} of #{gib(total)}")
        reached
      end

      private def gib(value : Int64) : String
        "#{(value / 1024.0 ** 3).round(1)} GB"
      end
    end
  end
end
