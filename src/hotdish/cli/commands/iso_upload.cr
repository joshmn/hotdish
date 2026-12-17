module Hotdish
  module CLI
    module Commands
      class IsoUpload
        def initialize(@argv : Array(String))
        end

        def call : Int32
          host = nil
          name = nil
          checksum = nil
          json = false
          banner = "iso upload <file> --host name [--name file.iso] [--sha256 hex] [--json]"
          parsed = Args.scan(@argv, banner) do |parser|
            parser.on("--host NAME", "host that keeps the ISO") { |value| host = value }
            parser.on("--name FILE", "file name to save it under, ending in .iso") { |value| name = value }
            parser.on("--sha256 HEX", "sha256 to check the file against once it's uploaded") { |value| checksum = value }
            parser.on("--json", "print the raw api response as json") { json = true }
          end
          path = Args.exactly(parsed, 1, banner).first
          target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
          raise Failure.new("#{path} isn't a file") unless File.file?(path)
          size = File.size(path).to_i64
          api = ClientCommands.client
          begun = api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos/uploads", {"name" => name || File.basename(path), "size_bytes" => size})
          iso_id = begun["iso"]["id"].as_i64
          chunk = begun["chunk_bytes"]?.try(&.as_i?) || 4 * 1024 * 1024
          offset = begun["offset"]?.try(&.as_i64?) || 0_i64
          STDERR.puts "resuming at #{offset // (1024 * 1024)} MB" if offset > 0
          buffer = Bytes.new(chunk)
          last_report = Time.instant
          File.open(path) do |file|
            file.seek(offset)
            while offset < size
              count = file.read(buffer)
              raise Failure.new("#{path} got shorter in the middle of the upload") if count == 0
              answer = UploadPiece.new.upload_piece(api, iso_id, offset, buffer[0, count])
              offset = answer
              file.seek(offset)
              if Time.instant - last_report >= 2.seconds || offset >= size
                last_report = Time.instant
                STDERR.puts "sent #{offset // (1024 * 1024)} of #{size // (1024 * 1024)} MB"
              end
            end
          end
          done = api.post("/api/v1/isos/#{iso_id}/upload/finish", {"sha256" => checksum || ""})
          ClientCommands.show(done, json) { |body| "uploaded #{body["iso"]["name"].as_s}, sha256 #{body["iso"]["sha256"]?.try(&.as_s?) || "-"}\n" }
        end
      end
    end
  end
end
