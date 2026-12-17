module Hotdish
  class LocalHost < Host
    class IsoUpload
      def initialize(@host : LocalHost)
      end

      def start_iso_upload(upload : HostTypes::IsoUpload) : Int64
        folder = IsoLibrary.new(@host).prepare_iso_folder(upload.folder)
        name = IsoLibrary.new(@host).iso_rule { IsoRules.check_name!(upload.name) }
        id = IsoLibrary.new(@host).iso_rule { IsoRules.check_upload_id!(upload.upload_id) }
        raise Error.new("an ISO can't be empty") if upload.size_bytes <= 0
        raise Error.new("#{name} is bigger than the #{IsoLibrary.new(@host).iso_size_text(IsoRules::MAX_BYTES)} Hot Dish allows for one ISO") if upload.size_bytes > IsoRules::MAX_BYTES
        raise Error.new("#{name} is already in #{folder}") if File.exists?(File.join(folder, name)) || File.symlink?(File.join(folder, name))
        part = upload_part(id)
        current = File.exists?(part) ? File.size(part).to_i64 : 0_i64
        meta = upload_meta(id)
        if File.exists?(meta)
          saved = HostTypes::IsoUpload.from_json(File.read(meta))
          unless saved.name == name && saved.size_bytes == upload.size_bytes && saved.folder == folder
            raise Error.new("upload #{id} was started for a different file, start a new one")
          end
        else
          current = 0_i64
          File.delete?(part)
        end
        needed = upload.size_bytes - current
        room = IsoLibrary.new(@host).iso_room(folder)
        raise Error.new("#{name} is #{IsoLibrary.new(@host).iso_size_text(upload.size_bytes)} and this host only has #{IsoLibrary.new(@host).iso_size_text(room)} free for it") if needed > room
        File.write(meta, upload.copy_with(folder: folder, name: name).to_json, perm: 0o600)
        File.open(part, "a", 0o600) { }
        current
      end

      def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
        id = IsoLibrary.new(@host).iso_rule { IsoRules.check_upload_id!(upload_id) }
        raise Error.new("a chunk can be at most #{IsoRules::CHUNK_BYTES} bytes") if data.size > IsoRules::CHUNK_BYTES
        meta = upload_meta(id)
        raise Error.new("upload #{id} isn't open on this host, start it again") unless File.exists?(meta)
        upload = HostTypes::IsoUpload.from_json(File.read(meta))
        part = upload_part(id)
        info = File.info?(part, follow_symlinks: false) || raise Error.new("upload #{id} lost its partial file, start it again")
        raise Error.new("the partial file for upload #{id} isn't a regular file") unless info.file?
        current = info.size.to_i64
        return current if offset + data.size <= current && offset < current
        raise Error.new("this host has #{current} bytes of the upload, so the next chunk has to start there, not at #{offset}") unless offset == current
        raise Error.new("that chunk goes past the #{upload.size_bytes} bytes the upload said it had") if current + data.size > upload.size_bytes
        File.open(part, "a") { |file| file.write(data) }
        current + data.size
      end

      def finish_iso_upload(upload : HostTypes::IsoUpload, sha256 : String?) : HostTypes::IsoAdded
        id = IsoLibrary.new(@host).iso_rule { IsoRules.check_upload_id!(upload.upload_id) }
        meta = upload_meta(id)
        raise Error.new("upload #{id} isn't open on this host") unless File.exists?(meta)
        saved = HostTypes::IsoUpload.from_json(File.read(meta))
        part = upload_part(id)
        size = File.size(part).to_i64
        raise Error.new("this host only has #{size} of #{saved.size_bytes} bytes, so the upload isn't done") unless size == saved.size_bytes
        digest = Digest::SHA256.new
        File.open(part) do |file|
          buffer = Bytes.new(1024 * 1024)
          while (count = file.read(buffer)) > 0
            digest.update(buffer[0, count])
          end
        end
        actual = digest.hexfinal
        if expected = sha256.try(&.strip.downcase.presence)
          unless actual == expected
            abort_iso_upload(id)
            raise Error.new("the sha256 of the uploaded file is #{actual}, not #{expected}, so it was thrown away")
          end
        end
        placed = IsoLibrary.new(@host).place_iso(saved.folder, part, saved.name)
        File.delete?(meta)
        HostTypes::IsoAdded.new(saved.name, placed, actual)
      end

      def abort_iso_upload(upload_id : String) : Nil
        id = IsoLibrary.new(@host).iso_rule { IsoRules.check_upload_id!(upload_id) }
        File.delete?(upload_part(id))
        File.delete?(upload_meta(id))
      end

      private def upload_part(id : String) : String
        File.join(IsoLibrary.new(@host).iso_staging, "upload-#{id}.part")
      end

      private def upload_meta(id : String) : String
        File.join(IsoLibrary.new(@host).iso_staging, "upload-#{id}.json")
      end
    end
  end
end
