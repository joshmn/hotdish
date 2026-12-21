require "./backups"
require "./naming"
require "./domain_xml"
require "./transfer"
require "./disk"
require "./qemu_img"

module Hotdish
  module Backups
    class RestoreDownloader
      alias Source = S3::Client | S3::UrlReader | Storage

      def self.source_for(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Source
        if urls = request.urls
          missing = (Naming::RESTORE_OBJECTS + request.data_disks.map(&.object)).reject { |name| urls.objects.has_key?(name) }
          raise Error.new("the panel didn't send download links for these objects: #{missing.join(", ")}") unless missing.empty?
          unsent = request.chain.count do |piece|
            !urls.pieces.has_key?(piece.object_prefix) ||
              request.data_disks.any? { |disk| !urls.piece_objects[piece.object_prefix]?.try(&.has_key?(Naming.data_disk_object(disk.name))) }
          end
          raise Error.new("the panel didn't send download links for #{unsent} earlier #{unsent == 1 ? "backup" : "backups"} in the chain") unless unsent == 0
          reporter.log("downloading through links from the panel, good until #{Time.unix(urls.expires_at).to_s("%Y-%m-%d %H:%M UTC")}")
          S3::UrlReader.new(urls, request.object_prefix)
        elsif destination = request.destination
          Storage.new(destination)
        elsif target = request.s3
          S3::Client.new(target)
        else
          raise Error.new("the panel didn't say where to download this backup from, it sent neither download links nor bucket details")
        end
      end

      def initialize(@source : Source, @request : HostTypes::RestoreRequest, @identity : String, @reporter : Jobs::Reporter)
      end

      RESTORING_SUFFIX = ".restoring"
      PIECE_SUFFIX     = ".piece"

      record Layer, prefix : String, object : String, sha256 : String, size_bytes : Int64, virtual_size : Int64, source_bytes : Int64

      def download_disk(destination : String) : String
        if @request.incremental?
          pieces = @request.chain + [@request.target_piece]
          RestoreDownloader.validate_pieces!(pieces, @request.expected_virtual_size)
          layers = pieces.map { |piece| Layer.new(piece.object_prefix, Naming::DISK_OBJECT, piece.sha256, piece.size_bytes, piece.virtual_size, piece.source_bytes) }
          return fetch_chain(destination, layers, @request.expected_virtual_size, nil)
        end
        layer = Layer.new(@request.object_prefix, Naming::DISK_OBJECT, @request.expected_sha256, @request.expected_size_bytes, @request.expected_virtual_size, @request.expected_source_bytes)
        fetch_object(destination, layer, nil)
      end

      def download_data_disk(disk : HostTypes::RestoreDisk, destination : String) : String
        if @request.incremental?
          layers = RestoreDownloader.data_disk_layers(@request, disk)
          return fetch_chain(destination, layers, disk.virtual_size, disk.name)
        end
        layer = Layer.new(@request.object_prefix, disk.object, disk.sha256, disk.size_bytes, disk.virtual_size, disk.source_bytes)
        fetch_object(destination, layer, disk.name)
      end

      def self.data_disk_layers(request : HostTypes::RestoreRequest, disk : HostTypes::RestoreDisk) : Array(Layer)
        layers = request.chain.map do |piece|
          found = piece.disk(disk.name) || raise Error.new("the earlier backup at #{piece.object_prefix} has no copy of the disk #{disk.name}, so this backup can't be restored")
          if found.sha256.empty? || found.size_bytes <= 0
            raise Error.new("no recorded checksum for the disk #{disk.name} in #{piece.object_prefix}, not restoring data the panel can't verify")
          end
          raise Error.new("the backups in this chain have different sizes for the disk #{disk.name}, so it can't be restored") unless found.virtual_size == disk.virtual_size
          Layer.new(piece.object_prefix, Naming.data_disk_object(disk.name), found.sha256, found.size_bytes, found.virtual_size, found.source_bytes)
        end
        layers << Layer.new(request.object_prefix, disk.object, disk.sha256, disk.size_bytes, disk.virtual_size, disk.source_bytes)
      end

      def self.validate_data_disks!(request : HostTypes::RestoreRequest) : Nil
        request.data_disks.each do |disk|
          raise Error.new("#{disk.name.inspect} isn't a disk name Hot Dish uses") unless disk.name.matches?(DomainXml::DATA_DISK_NAME)
          raise Error.new("#{disk.object.inspect} isn't an object name Hot Dish writes for a disk") unless disk.object.matches?(Naming::DATA_DISK_OBJECT)
          raise Error.new("no recorded checksum for the disk #{disk.name}, not restoring data the panel can't verify") if disk.sha256.empty? || disk.size_bytes <= 0
        end
        names = request.data_disks.map(&.name)
        raise Error.new("the backup lists the same extra disk twice") unless names.uniq.size == names.size
      end

      private def fetch_object(destination : String, layer : Layer, label : String?) : String
        directory = File.dirname(destination)
        Dir.mkdir_p(directory)
        needed = (layer.source_bytes * 1.1).to_i64
        free = Disk.free_bytes(directory)
        what = label ? "the restored disk #{label}" : "the restored disk"
        if free < needed
          raise CapacityError.new("#{directory} has #{Backups.human_bytes(free)} free but #{what} needs #{Backups.human_bytes(needed)}")
        end
        restoring = destination + RESTORING_SUFFIX
        File.delete?(restoring)
        begin
          @reporter.phase(label ? "download, decrypt and decompress #{label}" : "download, decrypt and decompress")
          result = Transfer.download_file(@source, layer.prefix + layer.object, restoring, @identity, @reporter)
          unless result.sha256 == layer.sha256
            raise Error.new("checksum mismatch#{label ? " on #{label}" : ""}: the download is #{result.sha256} but the panel recorded #{layer.sha256}")
          end
          unless result.bytes == layer.size_bytes
            raise Error.new("downloaded #{result.bytes} bytes#{label ? " of #{label}" : ""} but the panel recorded #{layer.size_bytes}")
          end
          @reporter.log(label ? "the checksum of #{label} matches the panel's record" : "the checksum matches the panel's record")
          @reporter.phase("checking the image")
          QemuImg.verify_qcow2(restoring, layer.virtual_size)
          restoring
        rescue ex
          File.delete?(restoring)
          raise ex
        end
      end

      private def fetch_chain(destination : String, layers : Array(Layer), virtual_size : Int64, label : String?) : String
        directory = File.dirname(destination)
        Dir.mkdir_p(directory)
        what = label ? "the disk #{label}" : "the disk"
        needed = (layers.sum(&.source_bytes) * 1.1).to_i64 + layers.max_of(&.source_bytes)
        free = Disk.free_bytes(directory)
        if free < needed
          raise CapacityError.new("#{directory} has #{Backups.human_bytes(free)} free but rebuilding #{what} from #{layers.size} backups needs #{Backups.human_bytes(needed)}")
        end
        restoring = destination + RESTORING_SUFFIX
        piece_path = destination + PIECE_SUFFIX
        File.delete?(restoring)
        File.delete?(piece_path)
        begin
          @reporter.log("#{label ? "the disk #{label} in " : ""}this backup builds on #{layers.size - 1} earlier #{layers.size == 2 ? "backup" : "backups"}, so all #{layers.size} get restored in order, oldest first")
          layers.each_with_index do |layer, index|
            @reporter.check_cancelled!
            step = " (#{index + 1} of #{layers.size})"
            step = " of #{label}#{step}" if label
            into = index == 0 ? restoring : piece_path
            @reporter.phase("download, decrypt and decompress#{step}")
            source = layer.prefix == @request.object_prefix ? @source : piece_reader(layer.prefix, layer.object)
            result = Transfer.download_file(source, layer.prefix + layer.object, into, @identity, @reporter)
            named = label ? "#{label} in #{layer.prefix}" : layer.prefix
            unless result.sha256 == layer.sha256
              raise Error.new("checksum mismatch on #{named}: the download is #{result.sha256} but the panel recorded #{layer.sha256}")
            end
            unless result.bytes == layer.size_bytes
              raise Error.new("downloaded #{result.bytes} bytes of #{named} but the panel recorded #{layer.size_bytes}")
            end
            @reporter.log("the checksum of #{named} matches the panel's record")
            @reporter.phase("checking the image#{step}")
            QemuImg.verify_qcow2(into, layer.virtual_size)
            next if index == 0
            @reporter.phase("applying changes#{step}")
            QemuImg.stack(piece_path, restoring)
            QemuImg.commit(piece_path)
            File.delete?(piece_path)
          end
          @reporter.phase(label ? "checking the rebuilt disk #{label}" : "checking the rebuilt disk")
          QemuImg.check(restoring)
          QemuImg.verify_qcow2(restoring, virtual_size)
          @reporter.log("rebuilt #{what} from #{layers.size} backups")
          restoring
        rescue ex
          File.delete?(restoring)
          File.delete?(piece_path)
          raise ex
        end
      end

      def self.validate_pieces!(pieces : Array(HostTypes::ChainPiece), virtual_size : Int64) : Nil
        prefixes = pieces.map(&.object_prefix)
        raise Error.new("the backup chain lists the same backup twice, so it can't be restored") unless prefixes.uniq.size == prefixes.size
        pieces.each do |piece|
          raise Error.new("#{piece.object_prefix.inspect} isn't a valid backup prefix, not restoring from it") unless Naming.valid_prefix?(piece.object_prefix)
          if piece.sha256.empty? || piece.size_bytes <= 0
            raise Error.new("no recorded checksum for #{piece.object_prefix}, not restoring data the panel can't verify")
          end
          unless piece.virtual_size == virtual_size
            raise Error.new("the backups in this chain have different disk sizes, so it can't be restored")
          end
        end
      end

      private def piece_reader(prefix : String, object : String) : S3::Client | S3::UrlReader | Storage
        urls = @request.urls
        return @source unless urls
        url = object == Naming::DISK_OBJECT ? urls.pieces[prefix]? : urls.piece_objects[prefix]?.try(&.[object]?)
        link = url || raise Error.new("the panel didn't send a download link for #{object} in the earlier backup at #{prefix}")
        S3::UrlReader.new(HostTypes::RestoreUrls.new({object => link}, urls.expires_at, download_kib: urls.download_kib), prefix)
      end
    end
  end
end
