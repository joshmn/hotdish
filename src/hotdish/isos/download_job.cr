module Hotdish
  module Isos
    class DownloadJob
      def initialize(@host : Host, @iso_id : Int64, @request : HostTypes::IsoDownload, @actor : Audit::Actor)
      end

      def enqueue : Int64
        params = {"iso" => @request.name, "url" => @request.url}
        @request.sha512.try { |value| params["sha512"] = value }
        subject = Jobs::Subject.iso(@iso_id, @request.name)
        Jobs.enqueue("iso.download", host_id: @host.id, actor: @actor, params: params, subject: subject, slots: [@host.id]) do |reporter|
          call(reporter)
        end
      rescue error
        Repo.delete(@iso_id)
        raise error
      end

      def details : Hash(String, String)
        checksum = @request.sha256 ? "sha256" : (@request.sha512 ? "sha512" : "none")
        {"host" => @host.name, "url" => @request.url, "folder" => @request.folder, "checksum" => checksum}
      end

      def call(reporter : Jobs::Reporter) : Nil
        reporter.check_cancelled!
        added = @host.download_iso(@request, reporter)
        Repo.set_ready(@iso_id, added.size_bytes, added.sha256)
        Audit.record("iso.downloaded", @actor, @request.name, details.merge({"sha256" => added.sha256, "size_bytes" => added.size_bytes.to_s}))
      rescue error
        Repo.set_failed(@iso_id, error.message.to_s)
        Audit.record("iso.downloaded", @actor, @request.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      ensure
        Events.publish("isos:#{@host.id}", "changed", {id: @iso_id})
      end
    end
  end
end
