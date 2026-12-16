module Hotdish
  module Monitoring
    abstract class Condition
      abstract def call(rule : Rule, now : Int64) : Findings
    end
  end
end
