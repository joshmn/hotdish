module Hotdish
  def self.on_terminate(&block : Nil ->)
    Signal::INT.trap { block.call(nil) }
    Signal::TERM.trap { block.call(nil) }
  end
end
