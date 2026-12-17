require "./iso_upload"
require "./iso_provision"
require "./iso_library"
require "./iso_download"
require "xml"
require "socket"
require "digest/sha256"
require "../isos/rules"
require "../host/iso_types"
require "./local_host"
require "./iso_install"

module Hotdish
  class LocalHost < Host
    ISO_HELPER_TIMEOUT = 30.minutes
    ISO_SPARE_BYTES    = 1024_i64 * 1024 * 1024

    property iso_url_check : Bool = true

    def iso_folder(folder : String) : HostTypes::IsoFolder
      IsoLibrary.new(self).iso_folder(folder)
    end

    def prepare_iso_folder(folder : String) : String
      IsoLibrary.new(self).prepare_iso_folder(folder)
    end

    def download_iso(request : HostTypes::IsoDownload, reporter : Jobs::Reporter) : HostTypes::IsoAdded
      IsoDownload.new(self).download_iso(request, reporter)
    end

    def start_iso_upload(upload : HostTypes::IsoUpload) : Int64
      IsoUpload.new(self).start_iso_upload(upload)
    end

    def iso_upload_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      IsoUpload.new(self).iso_upload_chunk(upload_id, offset, data)
    end

    def finish_iso_upload(upload : HostTypes::IsoUpload, sha256 : String?) : HostTypes::IsoAdded
      IsoUpload.new(self).finish_iso_upload(upload, sha256)
    end

    def abort_iso_upload(upload_id : String) : Nil
      IsoUpload.new(self).abort_iso_upload(upload_id)
    end

    def delete_iso(folder : String, name : String) : Nil
      IsoLibrary.new(self).delete_iso(folder, name)
    end

    def provision_iso(spec : HostTypes::IsoInstallSpec, reporter : Jobs::Reporter) : String
      IsoProvision.new(self).provision_iso(spec, reporter)
    end

    def eject_iso(name : String) : Array(String)
      IsoProvision.new(self).eject_iso(name)
    end
  end
end
