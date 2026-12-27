require "amber"
require "./current"

module Hotdish
  module Web
    module RequestData
      class BadRequest < Exception
      end

      class PayloadTooLarge < BadRequest
      end

      def self.form(context : HTTP::Server::Context) : HTTP::Params
        request = context.request
        request.raise_body_rejection!
        if cached = context.form_document
          return cached
        end
        unless Amber::Router::Params.media_type?(request.headers["Content-Type"]?, "multipart/form-data")
          return request.params.form_params
        end
        body = request.read_document_body
        request.body = IO::Memory.new(body)
        request.params.multipart_params
        request.body = IO::Memory.new(body)
        fields = HTTP::Params.new
        budget = request.param_budget
        Amber::Router::Parsers::Multipart.each_part(request, budget.limits) do |part|
          if part.filename.try(&.presence)
            budget.skip_bounded(part.body, budget.limits.max_file_bytes, "max_file_bytes")
          else
            fields.add(part.name, budget.read_value(part.body))
          end
        end
        context.form_document = fields
        fields
      rescue error : Amber::Exceptions::ParameterLimitExceeded
        raise PayloadTooLarge.new(error.message) if error.limit_name.ends_with?("_body_bytes")
        raise BadRequest.new(error.message)
      end

      def self.json(context : HTTP::Server::Context) : Hash(String, JSON::Any)
        request = context.request
        request.raise_body_rejection!
        if cached = context.json_document
          return cached
        end
        unless Amber::Router::Params.media_type?(request.headers["Content-Type"]?, "application/json")
          return {} of String => JSON::Any
        end
        body = request.read_document_body
        context.json_bytes = body.bytesize.to_i64
        document = body.empty? ? JSON::Any.new(nil) : JSON.parse(body)
        fields = case document.raw
                 when Hash
                   document.as_h
                 when Array
                   {"_json" => document}
                 else
                   {} of String => JSON::Any
                 end
        context.json_document = fields
        fields
      rescue error : Amber::Exceptions::ParameterLimitExceeded
        raise PayloadTooLarge.new(error.message) if error.limit_name.ends_with?("_body_bytes")
        raise BadRequest.new(error.message)
      rescue error : Amber::Exceptions::BadRequest
        raise PayloadTooLarge.new(error.message) if error.status_code == 413
        raise BadRequest.new(error.message)
      rescue error : JSON::ParseException
        raise BadRequest.new(error.message)
      end
    end

    class Halt < Exception
      getter status : Int32
      getter body : String

      def initialize(@status : Int32, @body : String)
        super(body)
      end
    end
  end
end
