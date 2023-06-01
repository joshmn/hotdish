require "http/server"
require "../web/current"
require "./realtime"
require "./recordings"

module Hotdish
  module Realtime
    module Access
      record Lookup, status : Int32, message : String, row : Recordings::Row? = nil, path : String? = nil, download : Bool = false

      def self.socket(user : Web::CurrentUser?, same_origin : Bool, write : Bool) : String?
        return "not signed in" unless user
        return "two-factor verification required" unless user.api_token? || user.totp_verified
        return "origin doesn't match the panel" unless same_origin
        return "this token is read only, so it can't make changes" if write && !user.can_write?
        nil
      end

      def self.recording(user : Web::CurrentUser?, raw_id : String) : Lookup
        return Lookup.new(401, "sign in first") unless user
        return Lookup.new(403, "tokens can't open recordings") if user.api_token?
        return Lookup.new(403, "two-factor verification required") unless user.totp_verified
        download = raw_id.ends_with?(".cast")
        id = raw_id.chomp(".cast").to_i64?
        return Lookup.new(404, "recording not found") unless id
        row = Recordings.find(id)
        path = Recordings.cast_file(id)
        return Lookup.new(404, "recording not found") unless row && path
        Lookup.new(200, "ok", row, path, download)
      end
    end
  end
end
