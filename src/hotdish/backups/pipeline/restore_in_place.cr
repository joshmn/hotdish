module Hotdish
  module Backups
    module Pipeline
      class RestoreInPlace
        def initialize(@request : HostTypes::RestoreRequest, @client : S3::Client | S3::UrlReader | Storage, @downloader : RestoreDownloader, @reporter : Jobs::Reporter)
        end

        def call : Nil
          name = @request.target_vm_name
          domain_xml = Virsh.dumpxml(name)
          disk = DomainXml.primary_disk(domain_xml, Paths.disk(name))
          path = disk.source || raise Error.new("#{name} has no disk file to restore over")
          raise Error.new("#{name}'s disk #{path} is missing, so it can't be restored in place. Restore it as a new VM instead") unless File.exists?(path)
          current = DomainXml.data_disks(domain_xml, disk)
          data_paths = @request.data_disks.map do |data|
            found = current.find { |item| item.name == data.name }
            unless found && File.exists?(found.path)
              raise Error.new("the backup has a disk called #{data.name} that #{name} no longer has, so it can't be restored in place. Restore it as a new VM instead")
            end
            found.path
          end
          left_alone = current.reject { |item| @request.data_disks.any? { |data| data.name == item.name } }
          unless left_alone.empty?
            @reporter.log("#{left_alone.map(&.name).join(", ")} isn't in this backup, leaving it as it is")
          end
          swaps = [path] + data_paths
          swaps.each do |item|
            previous = item + LocalPipeline::PREVIOUS_SUFFIX
            if File.exists?(previous)
              raise Error.new("#{previous} is left over from an earlier restore. Check it, then move or delete it before restoring again")
            end
          end
          fetched = [] of String
          begin
            fetched << @downloader.download_disk(path)
            @request.data_disks.each_with_index do |data, index|
              fetched << @downloader.download_data_disk(data, data_paths[index])
            end
          rescue ex
            fetched.each { |item| File.delete?(item) }
            raise ex
          end
          swapped = [] of String
          begin
            @reporter.check_cancelled!
            Checkpoints.invalidate(name, "the disk is being replaced by a restore", @reporter)
            @reporter.phase("stopping vm")
            stop_domain(name, @reporter)
            swaps.each_with_index do |item, index|
              File.rename(item, item + LocalPipeline::PREVIOUS_SUFFIX)
              swapped << item
              File.rename(fetched[index], item)
            end
            @reporter.phase("starting vm")
            Virsh.start(name)
            Pipeline::AgentWait.new.maybe_wait_for_agent(@request, name, @reporter)
          rescue ex
            fetched.each { |item| File.delete?(item) }
            roll_back(name, swapped, ex, @reporter) unless swapped.empty?
            raise ex
          end
          swaps.each { |item| File.delete?(item + LocalPipeline::PREVIOUS_SUFFIX) }
          @reporter.log("restored #{name} in place, the old disk is deleted")
        end

        private def roll_back(name : String, paths : Array(String), cause : ::Exception, reporter : Jobs::Reporter) : Nil
          reporter.log("the restore of #{name} failed (#{cause.message}), putting the old disk back")
          Virsh.destroy(name)
          paths.each do |path|
            File.delete?(path)
            File.rename(path + LocalPipeline::PREVIOUS_SUFFIX, path)
          end
          started = Virsh.run(["start", name], Virsh::SLOW)
          unless started.success?
            detail = started.stderr.strip.lines.last? || "no output"
            raise Error.new("the restore of #{name} failed (#{cause.message}) and the old disk is back at #{paths.first}, but #{name} wouldn't start: #{detail}")
          end
          reporter.log("the old disk is back and #{name} started again")
        end

        private def stop_domain(name : String, reporter : Jobs::Reporter) : Nil
          return unless Virsh.live?(name)
          Virsh.shutdown(name)
          60.times do
            return if Virsh.shut_off?(name)
            sleep 2.seconds
          end
          reporter.log("VM ignored the shutdown request, powering it off")
          Virsh.destroy(name)
          10.times do
            return if Virsh.shut_off?(name)
            sleep 1.second
          end
          raise Error.new("#{name} wouldn't shut down or power off")
        end
      end
    end
  end
end
