module Hotdish
  module Monitoring
    class RingBuffer
      CAPACITY = 1800

      getter capacity : Int32
      getter size : Int32 = 0

      @times : Array(Int64)
      @values : Array(Float64)
      @head : Int32 = 0

      def initialize(@capacity : Int32 = CAPACITY)
        @times = Array(Int64).new(@capacity, 0_i64)
        @values = Array(Float64).new(@capacity, 0.0)
      end

      def push(ts : Int64, value : Float64) : Nil
        @times[@head] = ts
        @values[@head] = value
        @head = (@head + 1) % @capacity
        @size += 1 if @size < @capacity
      end

      def empty? : Bool
        @size == 0
      end

      def each(& : Int64, Float64 ->) : Nil
        start = (@head - @size) % @capacity
        @size.times do |offset|
          index = (start + offset) % @capacity
          yield @times[index], @values[index]
        end
      end

      def to_a : Array({Int64, Float64})
        points = Array({Int64, Float64}).new(@size)
        each { |ts, value| points << {ts, value} }
        points
      end

      def window(from : Int64, to : Int64 = Int64::MAX) : Array({Int64, Float64})
        points = [] of {Int64, Float64}
        each { |ts, value| points << {ts, value} if ts >= from && ts <= to }
        points
      end

      def first : {Int64, Float64}?
        return nil if empty?
        index = (@head - @size) % @capacity
        {@times[index], @values[index]}
      end

      def last : {Int64, Float64}?
        return nil if empty?
        index = (@head - 1) % @capacity
        {@times[index], @values[index]}
      end
    end
  end
end
