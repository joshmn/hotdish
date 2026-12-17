module Hotdish
  class LocalHost < Host
    class IsoDownload
      def initialize(@host : LocalHost)
      end

      def download_iso(request : HostTypes::IsoDownload, reporter : Jobs::Reporter) : HostTypes::IsoAdded
        folder = IsoLibrary.new(@host).prepare_iso_folder(request.folder)
        name = IsoLibrary.new(@host).iso_rule { IsoRules.check_name!(request.name) }
        raise Error.new("#{name} is already in #{folder}") if File.exists?(File.join(folder, name)) || File.symlink?(File.join(folder, name))
        check_iso_url!(request.url)
        staging = IsoLibrary.new(@host).iso_staging
        partial = File.join(staging, "download-#{Random::Secure.hex(8)}.part")
        begin
          reporter.phase("checking the size of #{name}")
          announced = iso_announced_size(request.url)
          limit = IsoLibrary.new(@host).iso_room(folder)
          if size = announced
            raise Error.new("#{name} is #{IsoLibrary.new(@host).iso_size_text(size)} and this host only has #{IsoLibrary.new(@host).iso_size_text(limit)} free for it") if size > limit
            raise Error.new("#{name} is bigger than the #{IsoLibrary.new(@host).iso_size_text(IsoRules::MAX_BYTES)} Hot Dish allows for one ISO") if size > IsoRules::MAX_BYTES
          end
          reporter.phase("downloading #{name}")
          digests = @host.image_fetcher.download(request.url, partial, reporter, sha512: !request.sha512.nil?, limit: Math.min(limit, IsoRules::MAX_BYTES), guard: iso_guard)
          reporter.check_cancelled!
          if expected = request.sha256
            raise Error.new("the sha256 of #{name} is #{digests["sha256"]}, not the #{expected} you gave, so it was thrown away") unless digests["sha256"] == expected.downcase
            reporter.log("sha256 matches #{expected.downcase}")
          end
          if expected = request.sha512
            raise Error.new("the sha512 of #{name} doesn't match the one you gave, so it was thrown away") unless digests["sha512"]? == expected.downcase
            reporter.log("sha512 matches")
          end
          reporter.phase("saving #{name} in #{folder}")
          size = IsoLibrary.new(@host).place_iso(folder, partial, name)
          reporter.log("#{name} is in #{folder}, #{IsoLibrary.new(@host).iso_size_text(size)}, sha256 #{digests["sha256"]}")
          HostTypes::IsoAdded.new(name, size, digests["sha256"])
        ensure
          File.delete?(partial)
        end
      end

      private def iso_announced_size(url : String) : Int64?
        @host.image_fetcher.get(url, guard: iso_guard) { |response| response.headers["Content-Length"]?.try(&.to_i64?) }
      end

      private def iso_guard : Proc(String, Nil)
        ->(url : String) { check_iso_url!(url); nil }
      end

      private def check_iso_url!(url : String) : Nil
        @host.check_download_url!(url, "ISO links", @host.iso_url_check)
      end
    end
  end
end
