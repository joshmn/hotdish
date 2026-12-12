require "openapi-generator"
require "../../src/hotdish/web/api/reference"

module OpenAPI
  module Generator
    module Serializable
      module OpenAPI
        alias Schema = ::OpenAPI::Schema
        alias Reference = ::OpenAPI::Reference
      end
    end
  end
end

module Hotdish
  module Web
    module Api
      class Routes < OpenAPI::Generator::RoutesProvider::Base
        def generate(output : Path) : Nil
          OpenAPI::Generator.generate(self, options: {output: output}, base_document: Reference::BASE)
        end

        def route_mappings : Array(OpenAPI::Generator::RouteMapping)
          Reference.routes.map do |route|
            spec = route.operation
            key = spec.operation_id || raise ArgumentError.new("missing operation ID for #{route.path}")
            OpenAPI::Generator::Controller::CONTROLLER_OPS[key] = YAML.parse(spec.to_json)
            {route.method, route.path, key, [] of String}
          end
        end
      end
    end
  end
end
