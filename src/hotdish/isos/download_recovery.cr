module Hotdish
  module Isos
    module DownloadRecovery
      def self.install_waiting : Nil
        Jobs::Slots.register("iso.download") do |job|
          iso_id = job.subject_id || raise Error.new("job #{job.id} has no ISO")
          iso = Repo.find?(iso_id) || raise Error.new("the ISO for job #{job.id} is gone")
          link = iso.source_url || raise Error.new("the ISO for job #{job.id} has no link")
          host = Hosts.get?(job.host_id) || raise Error.new("the host for job #{job.id} isn't connected")
          folder = Folder.folder_for(host.id)
          sha512 = Hash(String, String).from_json(job.params)["sha512"]?
          request = HostTypes::IsoDownload.new(folder, iso.name, link, iso.sha256, sha512)
          download = DownloadJob.new(host, iso_id, request, job.audit_actor)
          ->(reporter : Jobs::DatabaseReporter) { download.call(reporter) }
        end
      end
    end
  end
end
