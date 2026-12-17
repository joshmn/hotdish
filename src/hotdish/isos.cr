require "uri"
require "./isos/rules"
require "./host"
require "./hosts"
require "./audit"
require "./settings"
require "./events"
require "./jobs/runner"
require "./vms/errors"

module Hotdish
  module Isos
    class Error < VMs::ValidationError
    end

    class InUse < VMs::Error
    end

    Log = ::Log.for("isos")

    FOLDER_SETTING = "iso.folder"
    VIRTIO_URL     = "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
    VIRTIO_NAME    = "virtio-win.iso"

    record Iso,
      id : Int64,
      host_id : Int64,
      name : String,
      size_bytes : Int64?,
      sha256 : String?,
      source : String,
      source_url : String?,
      status : String,
      job_id : Int64?,
      upload_id : String?,
      error : String?,
      created_by : String,
      created_at : Int64,
      updated_at : Int64 do
      include JSON::Serializable

      COLUMNS = "id, host_id, name, size_bytes, sha256, source, source_url, status, job_id, upload_id, error, created_by, created_at, updated_at"

      def self.from_rs(rs : DB::ResultSet) : Iso
        new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int64?), rs.read(String?), rs.read(String),
          rs.read(String?), rs.read(String), rs.read(Int64?), rs.read(String?), rs.read(String?), rs.read(String),
          rs.read(Int64), rs.read(Int64))
      end

      def ready? : Bool
        status == "ready"
      end

      def busy? : Bool
        status == "downloading" || status == "uploading"
      end
    end

    record Listing, isos : Array(Iso), folder : String, free_bytes : Int64?, total_bytes : Int64?, error : String?

    module Repo
      def self.for_host(host_id : Int64) : Array(Iso)
        Hotdish.db.reader.query_all("SELECT #{Iso::COLUMNS} FROM isos WHERE host_id = ? ORDER BY name", host_id) { |rs| Iso.from_rs(rs) }
      end

      def self.ready_for_host(host_id : Int64) : Array(Iso)
        for_host(host_id).select(&.ready?)
      end

      def self.all_ready : Array(Iso)
        Hotdish.db.reader.query_all("SELECT #{Iso::COLUMNS} FROM isos WHERE status = 'ready' ORDER BY host_id, name") { |rs| Iso.from_rs(rs) }
      end

      def self.find?(id : Int64) : Iso?
        Hotdish.db.reader.query_one?("SELECT #{Iso::COLUMNS} FROM isos WHERE id = ?", id) { |rs| Iso.from_rs(rs) }
      end

      def self.find!(id : Int64) : Iso
        find?(id) || raise VMs::NotFoundError.new("that ISO doesn't exist")
      end

      def self.find_by_name?(host_id : Int64, name : String) : Iso?
        Hotdish.db.reader.query_one?("SELECT #{Iso::COLUMNS} FROM isos WHERE host_id = ? AND name = ?", host_id, name) { |rs| Iso.from_rs(rs) }
      end

      def self.users(iso_id : Int64) : Array(String)
        Hotdish.db.reader.query_all(<<-SQL, iso_id, iso_id, as: String)
          SELECT v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE i.ejected_at IS NULL AND (i.iso_id = ? OR i.drivers_iso_id = ?) ORDER BY v.name
          SQL
      end

      def self.users_for(ids : Array(Int64)) : Hash(Int64, Array(String))
        found = {} of Int64 => Array(String)
        return found if ids.empty?
        marks = Array.new(ids.size, "?").join(", ")
        args = ids + ids
        Hotdish.db.reader.query_each(<<-SQL, args: args.map(&.as(DB::Any))) do |rs|
          SELECT i.iso_id, i.drivers_iso_id, v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE i.ejected_at IS NULL AND (i.iso_id IN (#{marks}) OR i.drivers_iso_id IN (#{marks})) ORDER BY v.name
          SQL
          iso_id = rs.read(Int64?)
          drivers_id = rs.read(Int64?)
          name = rs.read(String)
          (found[iso_id] ||= [] of String) << name if iso_id && ids.includes?(iso_id)
          (found[drivers_id] ||= [] of String) << name if drivers_id && drivers_id != iso_id && ids.includes?(drivers_id)
        end
        found
      end

      def self.set_ready(id : Int64, size : Int64, sha256 : String) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET status = 'ready', size_bytes = ?, sha256 = ?, error = NULL, upload_id = NULL, updated_at = unixepoch() WHERE id = ?", size, sha256, id)
      end

      def self.set_failed(id : Int64, error : String) : Nil
        Hotdish.db.writer.exec("UPDATE isos SET status = 'failed', error = ?, updated_at = unixepoch() WHERE id = ?", error, id)
      end

      def self.delete(id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM isos WHERE id = ?", id)
      end
    end

    def self.default_folder : String
      Settings.string(FOLDER_SETTING).strip.presence || IsoRules::DEFAULT_FOLDER
    end

    def self.host_folder(host_id : Int64) : String?
      Hotdish.db.reader.query_one?("SELECT iso_folder FROM hosts WHERE id = ?", host_id, as: String?).try(&.presence)
    end

    def self.folder_for(host_id : Int64) : String
      host_folder(host_id) || default_folder
    end

    def self.check_folder!(folder : String) : String
      IsoRules.check_folder!(folder)
    rescue error : IsoRules::Refused
      raise Error.new(error.message.to_s)
    end

    def self.set_folder(host : Host, raw : String, actor : Audit::Actor) : String?
      folder = raw.strip.presence
      checked = folder.try { |value| check_folder!(value) }
      previous = folder_for(host.id)
      wanted = checked || default_folder
      if wanted != previous
        refuse_busy_folder!(host.id, previous, "")
        raise Error.new(host.iso_refusal) unless host.supports?("isos")
        begin
          host.prepare_iso_folder(wanted)
        rescue error : Host::Error
          Audit.record("host.iso_folder", actor, host.name, {"folder" => wanted, "error" => error.message.to_s}, Audit::Result::Failed)
          raise Error.new(error.message.to_s)
        end
      end
      Hotdish.db.writer.exec("UPDATE hosts SET iso_folder = ? WHERE id = ?", checked, host.id)
      Audit.record("host.iso_folder", actor, host.name, {"folder" => wanted, "previous" => previous})
      checked
    end

    def self.set_default_folder(raw : String, actor : Audit::Actor) : Nil
      folder = raw.strip.presence
      checked = folder.try { |value| check_folder!(value) }
      refuse_busy_default!(checked || IsoRules::DEFAULT_FOLDER)
      Settings.set(FOLDER_SETTING, checked || "")
      Audit.record("settings.iso_folder", actor, nil, {"folder" => checked || IsoRules::DEFAULT_FOLDER})
    end

    def self.default_folder_problem(raw : String) : String?
      wanted = raw.strip.presence.try { |value| IsoRules.check_folder!(value) } || IsoRules::DEFAULT_FOLDER
      refuse_busy_default!(wanted)
      nil
    rescue IsoRules::Refused
      nil
    rescue error : Error
      error.message
    end

    private def self.refuse_busy_default!(wanted : String) : Nil
      previous = default_folder
      return if wanted == previous
      following = Hotdish.db.reader.query_all("SELECT id, name FROM hosts WHERE iso_folder IS NULL OR iso_folder = '' ORDER BY name", as: {Int64, String})
      following.each { |(id, name)| refuse_busy_folder!(id, previous, " on #{name}") }
    end

    private def self.refuse_busy_folder!(host_id : Int64, previous : String, where : String) : Nil
      busy = Hotdish.db.reader.query_all(<<-SQL, host_id, as: String)
        SELECT v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
        WHERE v.host_id = ? AND i.ejected_at IS NULL ORDER BY v.name
        SQL
      unless busy.empty?
        raise Error.new("#{busy.join(", ")} still #{busy.size == 1 ? "has an ISO" : "have ISOs"} in the CD drive from #{previous}#{where}. Eject #{busy.size == 1 ? "it" : "them"} before moving the ISO folder")
      end
      arriving = Hotdish.db.reader.query_all("SELECT name FROM isos WHERE host_id = ? AND status IN ('uploading', 'downloading') ORDER BY name", host_id, as: String)
      return if arriving.empty?
      raise Error.new("#{arriving.join(", ")} #{arriving.size == 1 ? "is" : "are"} still on the way into #{previous}#{where}. Let #{arriving.size == 1 ? "it" : "them"} finish or cancel #{arriving.size == 1 ? "it" : "them"} before moving the ISO folder")
    end

    def self.listing(host : Host) : Listing
      folder = folder_for(host.id)
      settle_stale(host.id)
      unless host.supports?("isos")
        return Listing.new(Repo.for_host(host.id), folder, nil, nil, host.iso_refusal)
      end
      found = host.iso_folder(folder)
      sync(host.id, found)
      Listing.new(Repo.for_host(host.id), folder, found.free_bytes, found.total_bytes, nil)
    rescue error : Host::Error
      Listing.new(Repo.for_host(host.id), folder_for(host.id), nil, nil, error.message)
    end

    def self.sync(host_id : Int64, found : HostTypes::IsoFolder) : Nil
      on_disk = found.files.to_h { |file| {file.name, file} }
      known = Repo.for_host(host_id)
      known.each do |iso|
        next unless iso.ready?
        next if on_disk.has_key?(iso.name)
        if Repo.users(iso.id).empty?
          Repo.delete(iso.id)
        else
          Repo.set_failed(iso.id, "#{iso.name} is no longer in #{found.folder}")
        end
      end
      names = known.map(&.name).to_set
      on_disk.each do |name, file|
        if iso = known.find { |entry| entry.name == name && entry.status == "failed" && entry.error.to_s.includes?("no longer in") }
          Hotdish.db.writer.exec("UPDATE isos SET status = 'ready', error = NULL, size_bytes = ?, updated_at = unixepoch() WHERE id = ?", file.size_bytes, iso.id)
          next
        end
        next if names.includes?(name)
        Hotdish.db.writer.exec(<<-SQL, host_id, name, file.size_bytes)
          INSERT OR IGNORE INTO isos (host_id, name, size_bytes, source, status, created_by) VALUES (?, ?, ?, 'found', 'ready', 'found in the folder')
          SQL
      end
    end

    def self.settle_stale(host_id : Int64) : Nil
      Hotdish.db.writer.exec(<<-SQL, host_id)
        UPDATE isos SET status = 'failed', error = 'the download stopped before it finished', updated_at = unixepoch()
        WHERE host_id = ? AND status = 'downloading'
          AND (job_id IS NULL OR job_id IN (SELECT id FROM jobs WHERE status NOT IN ('queued', 'waiting', 'running')))
        SQL
    end

    def self.parse_checksum(raw : String?) : {String?, String?}
      text = raw.to_s.strip.downcase
      return {nil, nil} if text.empty?
      text = text.lchop("sha256:").lchop("sha512:").strip if text.starts_with?("sha256:") || text.starts_with?("sha512:")
      return {text, nil} if text.matches?(/\A[0-9a-f]{64}\z/)
      return {nil, text} if text.matches?(/\A[0-9a-f]{128}\z/)
      raise Error.new("a checksum is 64 hex characters for SHA-256 or 128 for SHA-512")
    end

    def self.add_url(host : Host, url : String, name : String?, checksum : String?, actor : Audit::Actor) : {Iso, Int64}
      link = url.strip
      uri = URI.parse(link) rescue raise Error.new("#{link} isn't a valid link")
      raise Error.new("ISO links must start with https://") unless uri.scheme == "https" && uri.host.presence
      file_name = name.try(&.strip.presence) || IsoRules.name_from_url(link)
      raise Error.new("couldn't work out a name from that link, give the ISO a name") if file_name.empty?
      file_name = begin
        IsoRules.check_name!(file_name)
      rescue refused : IsoRules::Refused
        raise Error.new(refused.message.to_s)
      end
      sha256, sha512 = parse_checksum(checksum)
      raise Error.new(host.iso_refusal) unless host.supports?("isos")
      raise Error.new("#{host.name} already has an ISO called #{file_name}") if Repo.find_by_name?(host.id, file_name)
      folder = folder_for(host.id)
      iso_id = insert(host.id, file_name, "url", link, "downloading", actor, sha256)
      request = HostTypes::IsoDownload.new(folder, file_name, link, sha256, sha512)
      details = {"host" => host.name, "url" => link, "folder" => folder, "checksum" => sha256 ? "sha256" : (sha512 ? "sha512" : "none")}
      job_id = begin
        params = {"iso" => file_name, "url" => link}
        sha512.try { |value| params["sha512"] = value }
        Jobs.enqueue("iso.download", host_id: host.id, actor: actor, params: params, subject: Jobs::Subject.iso(iso_id, file_name), slots: [host.id]) do |reporter|
          run_download(host, iso_id, file_name, request, details, actor, reporter)
        end
      rescue error
        Repo.delete(iso_id)
        raise error
      end
      Hotdish.db.writer.exec("UPDATE isos SET job_id = ? WHERE id = ?", job_id, iso_id)
      Audit.record("iso.download", actor, file_name, details.merge({"job_id" => job_id.to_s}))
      {Repo.find!(iso_id), job_id}
    end

    def self.run_download(host : Host, iso_id : Int64, file_name : String, request : HostTypes::IsoDownload, details : Hash(String, String), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
      reporter.check_cancelled!
      added = host.download_iso(request, reporter)
      Repo.set_ready(iso_id, added.size_bytes, added.sha256)
      Audit.record("iso.downloaded", actor, file_name, details.merge({"sha256" => added.sha256, "size_bytes" => added.size_bytes.to_s}))
    rescue error
      Repo.set_failed(iso_id, error.message.to_s)
      Audit.record("iso.downloaded", actor, file_name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
      raise error
    ensure
      Events.publish("isos:#{host.id}", "changed", {id: iso_id})
    end

    def self.install_waiting : Nil
      Jobs::Slots.register("iso.download") do |job|
        iso_id = job.subject_id || raise Error.new("job #{job.id} has no ISO")
        iso = Repo.find?(iso_id) || raise Error.new("the ISO for job #{job.id} is gone")
        link = iso.source_url || raise Error.new("the ISO for job #{job.id} has no link")
        host = Hosts.get?(job.host_id) || raise Error.new("the host for job #{job.id} isn't connected")
        folder = folder_for(host.id)
        sha512 = Hash(String, String).from_json(job.params)["sha512"]?
        request = HostTypes::IsoDownload.new(folder, iso.name, link, iso.sha256, sha512)
        details = {"host" => host.name, "url" => link, "folder" => folder, "checksum" => iso.sha256 ? "sha256" : (sha512 ? "sha512" : "none")}
        actor = job.audit_actor
        ->(reporter : Jobs::DatabaseReporter) { run_download(host, iso_id, iso.name, request, details, actor, reporter) }
      end
    end

    def self.add_virtio(host : Host, actor : Audit::Actor) : {Iso, Int64}
      add_url(host, VIRTIO_URL, VIRTIO_NAME, nil, actor)
    end

    def self.begin_upload(host : Host, name : String, size_bytes : Int64, actor : Audit::Actor) : {Iso, Int64}
      file_name = begin
        IsoRules.check_name!(name)
      rescue refused : IsoRules::Refused
        raise Error.new(refused.message.to_s)
      end
      raise Error.new("an ISO can't be empty") if size_bytes <= 0
      raise Error.new("an ISO can't be bigger than #{IsoRules::MAX_BYTES // (1024_i64 * 1024 * 1024)} GB") if size_bytes > IsoRules::MAX_BYTES
      raise Error.new(host.iso_refusal) unless host.supports?("isos")
      if existing = Repo.find_by_name?(host.id, file_name)
        if existing.status == "uploading" && (upload_id = existing.upload_id) && existing.size_bytes == size_bytes
          offset = host.start_iso_upload(HostTypes::IsoUpload.new(folder_for(host.id), upload_id, file_name, size_bytes))
          return {existing, offset}
        end
        raise Error.new("#{host.name} already has an ISO called #{file_name}")
      end
      upload_id = Random::Secure.hex(16)
      folder = folder_for(host.id)
      iso_id = insert(host.id, file_name, "upload", nil, "uploading", actor, nil, upload_id, size_bytes)
      begin
        offset = host.start_iso_upload(HostTypes::IsoUpload.new(folder, upload_id, file_name, size_bytes))
      rescue error : Host::Error
        Repo.delete(iso_id)
        Audit.record("iso.upload", actor, file_name, {"host" => host.name, "error" => error.message.to_s}, Audit::Result::Failed)
        raise Error.new(error.message.to_s)
      end
      Audit.record("iso.upload", actor, file_name, {"host" => host.name, "folder" => folder, "size_bytes" => size_bytes.to_s})
      {Repo.find!(iso_id), offset}
    end

    def self.upload_chunk(iso : Iso, offset : Int64, data : Bytes) : Int64
      raise Error.new("#{iso.name} isn't being uploaded") unless iso.status == "uploading"
      upload_id = iso.upload_id || raise Error.new("#{iso.name} has no upload in progress")
      raise Error.new("an upload chunk can't be bigger than #{IsoRules::CHUNK_BYTES // (1024 * 1024)} MB") if data.size > IsoRules::CHUNK_BYTES
      host = host_for(iso)
      host.iso_upload_chunk(upload_id, offset, data)
    rescue error : Host::Error
      raise Error.new(error.message.to_s)
    end

    def self.finish_upload(iso : Iso, sha256 : String?, actor : Audit::Actor) : Iso
      raise Error.new("#{iso.name} isn't being uploaded") unless iso.status == "uploading"
      upload_id = iso.upload_id || raise Error.new("#{iso.name} has no upload in progress")
      size = iso.size_bytes || raise Error.new("#{iso.name} has no size on record")
      expected, sha512 = parse_checksum(sha256)
      raise Error.new("uploads can only be checked against a sha256 checksum, and that's a sha512. Use the sha256 or leave it empty") if sha512
      host = host_for(iso)
      begin
        added = host.finish_iso_upload(HostTypes::IsoUpload.new(folder_for(iso.host_id), upload_id, iso.name, size), expected)
      rescue error : Host::Error
        message = error.message.to_s
        if message.includes?("thrown away")
          Repo.delete(iso.id)
        end
        Audit.record("iso.uploaded", actor, iso.name, {"host" => host.name, "error" => message}, Audit::Result::Failed)
        raise Error.new(message)
      end
      Repo.set_ready(iso.id, added.size_bytes, added.sha256)
      Audit.record("iso.uploaded", actor, iso.name, {"host" => host.name, "sha256" => added.sha256, "size_bytes" => added.size_bytes.to_s})
      Events.publish("isos:#{iso.host_id}", "changed", {id: iso.id})
      Repo.find!(iso.id)
    end

    def self.abort_upload(iso : Iso, actor : Audit::Actor) : Nil
      raise Error.new("#{iso.name} isn't being uploaded") unless iso.status == "uploading"
      if upload_id = iso.upload_id
        begin
          host_for(iso).abort_iso_upload(upload_id)
        rescue error : Host::Error | VMs::Error
          Log.warn { "couldn't clean up the upload of #{iso.name}: #{error.message}" }
        end
      end
      Repo.delete(iso.id)
      Audit.record("iso.upload_cancelled", actor, iso.name, {"host_id" => iso.host_id.to_s})
    end

    def self.delete(iso : Iso, actor : Audit::Actor) : Nil
      users = Repo.users(iso.id)
      unless users.empty?
        message = "#{users.join(", ")} #{users.size == 1 ? "has" : "have"} #{iso.name} in the CD drive. Eject #{users.size == 1 ? "it" : "them"} from #{users.size == 1 ? "that VM" : "those VMs"} first"
        Audit.record("iso.delete", actor, iso.name, {"error" => message}, Audit::Result::Failed)
        raise InUse.new(message)
      end
      raise Error.new("#{iso.name} is still downloading. Cancel the job first") if iso.status == "downloading"
      return abort_upload(iso, actor) if iso.status == "uploading"
      host = host_for(iso)
      if iso.ready? || iso.source == "found"
        begin
          host.delete_iso(folder_for(iso.host_id), iso.name)
        rescue error : Host::Error
          Audit.record("iso.delete", actor, iso.name, {"host" => host.name, "error" => error.message.to_s}, Audit::Result::Failed)
          raise Error.new(error.message.to_s)
        end
      end
      Repo.delete(iso.id)
      Audit.record("iso.delete", actor, iso.name, {"host" => host.name, "folder" => folder_for(iso.host_id)})
      Events.publish("isos:#{iso.host_id}", "changed", {id: iso.id})
    end

    def self.host_for(iso : Iso) : Host
      Hosts.get?(iso.host_id) || raise VMs::Error.new("the host that holds #{iso.name} isn't connected right now")
    end

    private def self.insert(host_id : Int64, name : String, source : String, url : String?, status : String, actor : Audit::Actor, sha256 : String?, upload_id : String? = nil, size : Int64? = nil) : Int64
      Hotdish.db.writer.exec(<<-SQL, host_id, name, source, url, status, sha256, upload_id, size, actor.name).last_insert_id
        INSERT INTO isos (host_id, name, source, source_url, status, sha256, upload_id, size_bytes, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL

    rescue error : SQLite3::Exception
      raise Error.new("there's already an ISO called #{name} on that host") if error.message.to_s.includes?("UNIQUE")
      raise error
    end
  end
end
