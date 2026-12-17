module Hotdish
  module Isos
    module Inputs
      class Name
        def initialize(@name : String)
        end

        def call : String
          IsoRules.check_name!(@name)
        rescue error : IsoRules::Refused
          raise Error.new(error.message.to_s)
        end
      end
    end
  end
end
