module Hotdish
  struct DurationText
    @total : Int64

    def initialize(seconds : Int | Float)
      @total = seconds.to_i64
    end

    def compact : String
      return "#{@total}s" if @total < 60
      return "#{@total // 60}m#{@total % 60}s" if @total < 3600
      "#{@total // 3600}h#{minutes}m"
    end

    def short : String
      return "#{@total}s" if @total < 60
      return "#{@total // 60}m" if @total < 3600
      minutes.zero? ? "#{@total // 3600}h" : "#{@total // 3600}h #{minutes}m"
    end

    def spaced : String
      return "#{@total} s" if @total < 60
      if @total < 3600
        return (@total % 60).zero? ? "#{minutes} min" : "#{minutes} min #{@total % 60} s"
      end
      minutes.zero? ? "#{@total // 3600} h" : "#{@total // 3600} h #{minutes} min"
    end

    private def minutes : Int64
      (@total % 3600) // 60
    end
  end
end
