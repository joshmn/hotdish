require "uri"

module Hotdish
  module S3
    record Resolved, uri : URI, virtual_host : Bool
  end
end
