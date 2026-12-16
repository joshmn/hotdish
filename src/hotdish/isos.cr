require "uri"
require "./isos/rules"
require "./host"
require "./hosts"
require "./audit"
require "./settings"
require "./events"
require "./jobs/runner"
require "./vms/errors"
require "./isos/iso"
require "./isos/listing"
require "./isos/repo"
require "./isos/folder"
require "./isos/folder_sync"
require "./isos/inputs/*"
require "./isos/download_job"
require "./isos/download_recovery"
require "./isos/commands/*"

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

    def self.default_folder : String
      Folder.default_folder
    end

    def self.host_folder(host_id : Int64) : String?
      Folder.host_folder(host_id)
    end

    def self.folder_for(host_id : Int64) : String
      Folder.folder_for(host_id)
    end

    def self.check_folder!(folder : String) : String
      Folder.check_folder!(folder)
    end

    def self.default_folder_problem(raw : String) : String?
      Folder.default_folder_problem(raw)
    end

    def self.set_folder(host : Host, raw : String, actor : Audit::Actor) : String?
      Commands::SetFolder.new(host, raw, actor).call
    end

    def self.set_default_folder(raw : String, actor : Audit::Actor) : Nil
      Commands::SetDefaultFolder.new(raw, actor).call
    end

    def self.listing(host : Host) : Listing
      Commands::RefreshListing.new(host).call
    end

    def self.sync(host_id : Int64, found : HostTypes::IsoFolder) : Nil
      FolderSync.new(host_id, found).call
    end

    def self.settle_stale(host_id : Int64) : Nil
      Repo.settle_stale(host_id)
    end

    def self.parse_checksum(raw : String?) : {String?, String?}
      Inputs::Checksum.new(raw).call
    end

    def self.add_url(host : Host, url : String, name : String?, checksum : String?, actor : Audit::Actor) : {Iso, Int64}
      Commands::Download.new(host, url, name, checksum, actor).call
    end

    def self.install_waiting : Nil
      DownloadRecovery.install_waiting
    end

    def self.add_virtio(host : Host, actor : Audit::Actor) : {Iso, Int64}
      add_url(host, VIRTIO_URL, VIRTIO_NAME, nil, actor)
    end

    def self.begin_upload(host : Host, name : String, size_bytes : Int64, actor : Audit::Actor) : {Iso, Int64}
      Commands::BeginUpload.new(host, name, size_bytes, actor).call
    end

    def self.upload_chunk(iso : Iso, offset : Int64, data : Bytes) : Int64
      Commands::UploadChunk.new(iso, offset, data).call
    end

    def self.finish_upload(iso : Iso, sha256 : String?, actor : Audit::Actor) : Iso
      Commands::FinishUpload.new(iso, sha256, actor).call
    end

    def self.abort_upload(iso : Iso, actor : Audit::Actor) : Nil
      Commands::AbortUpload.new(iso, actor).call
    end

    def self.delete(iso : Iso, actor : Audit::Actor) : Nil
      Commands::Delete.new(iso, actor).call
    end

    def self.host_for(iso : Iso) : Host
      Hosts.get?(iso.host_id) || raise VMs::Error.new("the host that holds #{iso.name} isn't connected right now")
    end
  end
end
