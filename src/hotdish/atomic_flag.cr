module Hotdish
  struct AtomicFlag
    @value : Atomic(Int32)

    def initialize(value : Bool)
      @value = Atomic(Int32).new(value ? 1 : 0)
    end

    def get : Bool
      @value.get != 0
    end

    def set(value : Bool) : Bool
      @value.set(value ? 1 : 0)
      value
    end

    def swap(value : Bool) : Bool
      @value.swap(value ? 1 : 0) != 0
    end

    def compare_and_set(old : Bool, value : Bool) : {Bool, Bool}
      previous, success = @value.compare_and_set(old ? 1 : 0, value ? 1 : 0)
      {previous != 0, success}
    end
  end
end
