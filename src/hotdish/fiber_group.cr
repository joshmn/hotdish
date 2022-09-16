module Hotdish
  class FiberGroup
    @count = 0
    @done = Channel(Nil).new

    def self.wait(& : FiberGroup ->) : Nil
      group = new
      yield group
      group.wait
    end

    def spawn(&block : ->) : Nil
      @count += 1
      ::spawn do
        begin
          block.call
        ensure
          @done.send(nil)
        end
      end
    end

    def wait : Nil
      @count.times { @done.receive }
    end
  end
end
