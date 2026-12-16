module Hotdish
  struct ByteSize
    LABELS        = {"B", "KB", "MB", "GB", "TB", "PB"}
    BINARY_LABELS = {"B", "KiB", "MiB", "GiB", "TiB"}

    @size : Float64
    @unit : Int32

    def self.binary(bytes : Int) : String
      new(bytes, BINARY_LABELS.size - 1).binary
    end

    def initialize(bytes : Int | Float, max_unit : Int32 = LABELS.size - 1)
      @size = bytes.to_f
      @unit = 0
      while @size >= 1024 && @unit < max_unit
        @size /= 1024
        @unit += 1
      end
    end

    def compact : String
      return "#{@size.to_i64} B" if @unit.zero?
      "#{rounded.to_s.chomp(".0")} #{LABELS[@unit]}"
    end

    def transfer : String
      return "#{@size.to_i64} B" if @unit.zero?
      "#{rounded} #{LABELS[@unit]}"
    end

    protected def binary : String
      return "#{@size.to_i64} B" if @unit.zero?
      "#{rounded} #{BINARY_LABELS[@unit]}"
    end

    def precise : String
      return "#{@size.to_i64} B" if @unit.zero?
      value = @size >= 100 ? @size.round.to_i64.to_s : @size.round(1).to_s.chomp(".0")
      "#{value} #{LABELS[@unit]}"
    end

    private def rounded : Float64
      @size.round(@size < 10 ? 1 : 0)
    end
  end
end
