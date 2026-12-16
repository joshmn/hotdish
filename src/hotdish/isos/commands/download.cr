module Hotdish
  module Isos
    module Commands
      class Download
        def initialize(@host : Host, @url : String, @name : String?, @checksum : String?, @actor : Audit::Actor)
        end

        def call : {Iso, Int64}
          link = @url.strip
          uri = URI.parse(link) rescue raise Error.new("#{link} isn't a valid link")
          raise Error.new("ISO links must start with https://") unless uri.scheme == "https" && uri.host.presence
          file_name = @name.try(&.strip.presence) || IsoRules.name_from_url(link)
          raise Error.new("couldn't work out a name from that link, give the ISO a name") if file_name.empty?
          file_name = Inputs::Name.new(file_name).call
          sha256, sha512 = Isos.parse_checksum(@checksum)
          raise Error.new(@host.iso_refusal) unless @host.supports?("isos")
          raise Error.new("#{@host.name} already has an ISO called #{file_name}") if Repo.find_by_name?(@host.id, file_name)
          folder = Folder.folder_for(@host.id)
          iso_id = Repo.insert(@host.id, file_name, @actor, source: "url", status: "downloading", url: link, sha256: sha256)
          request = HostTypes::IsoDownload.new(folder, file_name, link, sha256, sha512)
          job = DownloadJob.new(@host, iso_id, request, @actor)
          job_id = job.enqueue
          Repo.attach_job(iso_id, job_id)
          Audit.record("iso.download", @actor, file_name, job.details.merge({"job_id" => job_id.to_s}))
          {Repo.find!(iso_id), job_id}
        end
      end
    end
  end
end
