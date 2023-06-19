require "base64"
require "json"
require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module QemuAgent
        class Error < Host::Error
        end

        record ExecStatus, exited : Bool, exit_code : Int32, stdout : Bytes, stderr : Bytes

        def self.reply(text : String) : JSON::Any
          parsed = JSON.parse(text)
          if failure = parsed["error"]?
            raise Error.new(failure["desc"]?.try(&.as_s?) || failure.to_s)
          end
          parsed["return"]? || raise Error.new("the guest agent's reply has no return value")
        rescue error : JSON::ParseException | TypeCastError
          raise Error.new("the guest agent's reply isn't json: #{error.message}")
        end

        def self.pid(text : String) : Int64
          reply(text)["pid"].as_i64
        rescue error : KeyError | TypeCastError
          raise Error.new("the guest agent's reply has no pid: #{error.message}")
        end

        def self.handle(text : String) : Int64
          value = reply(text)
          value.as_i64? || raise Error.new("the guest agent's reply has no handle")
        end

        def self.exec_status(text : String) : ExecStatus
          value = reply(text)
          raise Error.new("the guest agent's status reply isn't an object") unless value.as_h?
          exited = value["exited"]?.try(&.as_bool?) || false
          return ExecStatus.new(false, 0, Bytes.empty, Bytes.empty) unless exited
          code = if signal = value["signal"]?.try(&.as_i?)
                   128 + signal
                 else
                   value["exitcode"]?.try(&.as_i?) || 0
                 end
          ExecStatus.new(true, code, decode(value["out-data"]?), decode(value["err-data"]?))
        rescue error : KeyError | TypeCastError | Base64::Error
          raise Error.new("the guest agent's status reply is malformed: #{error.message}")
        end

        def self.command(name : String) : String
          JSON.build do |json|
            json.object do
              json.field "execute", name
            end
          end
        end

        def self.command(name : String, & : JSON::Builder ->) : String
          JSON.build do |json|
            json.object do
              json.field "execute", name
              json.field "arguments" do
                json.object { yield json }
              end
            end
          end
        end

        private def self.decode(value : JSON::Any?) : Bytes
          encoded = value.try(&.as_s?)
          return Bytes.empty unless encoded && !encoded.empty?
          Base64.decode(encoded)
        end
      end
    end
  end
end
