require "baked_file_system"
require "http/server/handler"

module Hotdish
  module Web
    class Assets
      extend BakedFileSystem

      bake_folder "../../../public"
    end

    class AssetHandler
      include HTTP::Handler

      PREFIX = "/assets/"
      STAMP  = {{ `date +%s`.stringify.strip }}

      CONTENT_TYPES = {
        ".css"   => "text/css; charset=utf-8",
        ".js"    => "text/javascript; charset=utf-8",
        ".mjs"   => "text/javascript; charset=utf-8",
        ".svg"   => "image/svg+xml",
        ".png"   => "image/png",
        ".webp"  => "image/webp",
        ".ico"   => "image/x-icon",
        ".wasm"  => "application/wasm",
        ".map"   => "application/json",
        ".woff2" => "font/woff2",
      }

      def call(context : HTTP::Server::Context) : Nil
        path = context.request.path
        return call_next(context) unless path.starts_with?(PREFIX) && context.request.method.in?("GET", "HEAD")
        file = Assets.get?(path.lchop(PREFIX.rchop("/")))
        return call_next(context) unless file
        context.response.content_type = CONTENT_TYPES.fetch(File.extname(path), "application/octet-stream")
        context.response.headers["Cache-Control"] = context.request.query_params["v"]? == STAMP ? "public, max-age=31536000, immutable" : "no-cache"
        context.response.headers["X-Content-Type-Options"] = "nosniff"
        context.response.content_length = file.size
        IO.copy(file, context.response) unless context.request.method == "HEAD"
      end
    end
  end
end
