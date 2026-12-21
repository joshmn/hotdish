require "./sftp_client"

module Hotdish
  module Backups
    class Storage
      getter target : HostTypes::BackupTarget
      getter client : S3::Client | SftpClient

      def initialize(@target : HostTypes::BackupTarget)
        @client = @target.s3.try { |bucket| S3::Client.new(bucket, @target.transfer.part_bytes, transfer: @target.transfer) } || SftpClient.new(@target.ssh, @target.transfer)
      end

      def head(key : String) : Int64?
        client.head(target.key(key))
      end

      def put(key : String, body : String) : Nil
        client.put(target.key(key), body)
      end

      def get(key : String, limit : Int64 = 16_i64 * 1024 * 1024) : String
        client.get(target.key(key), limit)
      end

      def delete(key : String) : Nil
        client.delete(target.key(key))
      end

      def delete_prefix(prefix : String) : Int32
        client.delete_prefix(target.key(prefix))
      end

      def list(prefix : String) : Array(String)
        path = target.key(prefix)
        client.list(path).map { |file| prefix + file.lchop(path) }
      end

      def upload_stream(key : String, io : IO, size_hint : Int64? = nil, cancel : Proc(Nil)? = nil, before_complete : Proc(Nil)? = nil, &progress : Int64 ->) : S3::Upload
        client.upload_stream(target.key(key), io, size_hint, cancel, before_complete, &progress)
      end

      def download_stream(key : String, io : IO, cancel : Proc(Nil)? = nil, & : Int64, Int64? ->) : Int64
        client.download_stream(target.key(key), io, cancel) { |bytes, total| yield bytes, total }
      end
    end
  end
end
