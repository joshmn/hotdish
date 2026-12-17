module Hotdish
  module Isos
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

      def upload_id! : String
        raise Error.new("#{name} isn't being uploaded") unless status == "uploading"
        upload_id || raise Error.new("#{name} has no upload in progress")
      end

      def busy? : Bool
        status == "downloading" || status == "uploading"
      end
    end
  end
end
