require "../framework"
require "json"
require "../../vms/errors"
require "../../vms/vm"
require "../../host"

module Hotdish
  module Web
    module Api
      Log = ::Log.for("web.api")

      def self.status_for(error : Exception) : Int32
        case error
        when Hotdish::VMs::NotFoundError   then 404
        when Hotdish::VMs::ValidationError then 422
        when Hotdish::VMs::Error           then 409
        when Hotdish::Host::Error          then 502
        else                                    500
        end
      end

      def self.fail(env : HTTP::Server::Context, status : Int32, message : String) : String
        env.response.status_code = status
        {error: message}.to_json
      end

      def self.call(env : HTTP::Server::Context, & : -> String) : String
        env.response.content_type = "application/json"
        yield
      rescue error : Hotdish::VMs::CapacityError
        env.response.status_code = 409
        {error: error.message, reasons: error.reasons}.to_json
      rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
        Log.info { "api request refused: #{error.message}" }
        fail(env, status_for(error), error.message || "the request failed")
      rescue error : RequestData::PayloadTooLarge
        fail(env, 413, "the request body is too large")
      rescue error : JSON::ParseException | RequestData::BadRequest | Amber::Exceptions::BadRequest
        fail(env, 400, "the request body isn't valid JSON")
      rescue error
        Log.error(exception: error) { "api request failed" }
        fail(env, 500, "the panel hit an error, check the logs")
      end

      def self.vm(env : HTTP::Server::Context, & : Hotdish::VMs::VM -> String) : String
        call(env) do
          yield Hotdish::VMs::Repo.find_by_name!(env.request.matched_route.params["name"])
        end
      end
    end
  end
end
