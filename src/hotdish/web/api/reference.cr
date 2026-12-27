require "../auth_handler"
require "./operations"

module Hotdish
  module Web
    module Api
      module Reference
        BASE = {
          info:       {title: "Hot Dish API", version: "v1"},
          components: {security_schemes: {
            "reportingKey" => OpenAPI::SecurityScheme.new(type: "http", scheme: "bearer", description: "A write-only reporting key for one VM or host."),
            "bearer"       => OpenAPI::SecurityScheme.new(type: "http", scheme: "bearer", description: "Use a full token for writes."),
            "session"      => OpenAPI::SecurityScheme.new(type: "apiKey", in: "cookie", name: SESSION_COOKIE, description: "Session writes also require X-CSRF-Token."),
          }},
          security: [{"bearer" => [] of String}, {"session" => [] of String}],
        }

        record Route, method : String, path : String, operation : OpenAPI::Operation

        def self.routes : Array(Route)
          Amber::Server.router.list_of_drawn_routes.compact_map do |route|
            path = route.scope.to_s + route.resource
            next unless path.starts_with?("/api/v1/")
            names = [] of String
            template = path.gsub(/:(\w+)/) do
              names << $1
              "{#{$1}}"
            end
            controller = route.controller.split("::").last.rchop("Controller")
            operation = Operations::ALL["#{controller}.#{route.action}"]
            key = "#{route.verb.downcase}_#{controller.underscore}_#{route.action.to_s.lchop("api_")}"
            Route.new(route.verb.downcase, template, operation.build(key, controller, route.verb == "HEAD", names, path))
          end
        end

        class_getter json : String do
          paths = {} of String => Hash(String, OpenAPI::Operation)
          routes.each do |route|
            methods = paths[route.path] ||= {} of String => OpenAPI::Operation
            methods[route.method] = route.operation
          end
          BASE.merge(openapi: "3.0.1", paths: paths, components: OpenAPI::Components.new(**BASE[:components])).to_json
        end
      end
    end
  end
end
