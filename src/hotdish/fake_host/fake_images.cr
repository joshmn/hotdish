require "digest/sha256"
require "../host"

module Hotdish
  class FakeHost < Host
    @image_files = {} of String => HostTypes::ImageFile
    @image_files_seeded = false

    def list_images : Array(HostTypes::ImageFile)
      @fake.mutex.synchronize do
        seed_image_files
        @image_files.values.sort_by(&.file)
      end
    end

    def fetch_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : HostTypes::ImageFile
      reporter.phase(image.checksum.empty? ? "fetching checksums" : "checking the link")
      nap(0.2)
      file = File.basename(image.path)
      reporter.phase("downloading #{File.basename(image.source_url)}")
      total = 620_000_000_i64
      4.times do |index|
        nap(0.25)
        reporter.progress("downloading", bytes_done: total * (index + 1) // 4, bytes_total: total, rate: 50_000_000_i64)
        reporter.check_cancelled!
      end
      reporter.phase("swapping in #{file}")
      remember_image(image, total)
    end

    def delete_image(file : String) : Nil
      @fake.mutex.synchronize do
        seed_image_files
        raise NotFound.new("there is no image called #{file} on #{@name}") unless @image_files.delete(file)
      end
    end

    def remember_image(image : HostTypes::ImageSpec, size : Int64 = 620_000_000_i64) : HostTypes::ImageFile
      now = Time.utc.to_unix
      entry = HostTypes::ImageFile.new(
        file: File.basename(image.path),
        size_bytes: size,
        modified_at: now,
        sha256: Digest::SHA256.hexdigest("#{image.source_url}:#{image.checksum}"),
        source_url: image.source_url.presence,
        published: Time.utc.to_s("%a, %d %b %Y 00:00:00 GMT"),
        downloaded_at: now
      )
      @fake.mutex.synchronize do
        seed_image_files
        @image_files[entry.file] = entry
      end
      entry
    end

    private def seed_image_files : Nil
      return if @image_files_seeded
      @image_files_seeded = true
      file = arch == "arm64" ? "noble-server-cloudimg-arm64.img" : "noble-server-cloudimg-amd64.img"
      week_ago = Time.utc.to_unix - 7 * 86_400
      @image_files[file] = HostTypes::ImageFile.new(file, 618_000_000_i64, week_ago, Digest::SHA256.hexdigest(file), nil,
        "https://cloud-images.ubuntu.com/noble/current/#{file}", nil, week_ago)
    end
  end
end
